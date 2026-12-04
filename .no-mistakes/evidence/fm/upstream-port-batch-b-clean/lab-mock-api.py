import json,sys
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
log=sys.argv[1]
class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def send_json(self,o):
        b=json.dumps(o).encode(); self.send_response(200); self.send_header('content-type','application/json'); self.send_header('content-length',str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self.send_json({})
    def do_HEAD(self): self.send_response(200); self.end_headers()
    def do_POST(self):
        req=json.loads(self.rfile.read(int(self.headers.get('content-length',0))) or b'{}')
        if 'count_tokens' in self.path: return self.send_json({'input_tokens':1})
        if '/v1/messages' not in self.path: return self.send_json({})
        open(log,'a').write(json.dumps(req)+'\n')
        msgs=req.get('messages',[]); tools=[t.get('name') for t in req.get('tools',[])]
        had=any(isinstance(m.get('content'),list) and any(c.get('type')=='tool_result' for c in m['content']) for m in msgs)
        use='Bash' in tools and not had
        if use:
            block={'type':'tool_use','id':'toolu_lab1','name':'Bash','input':{}}
            delta={'type':'input_json_delta','partial_json':json.dumps({'command':'bin/fm-watch-arm.sh &','description':'arm watcher'})}; stop='tool_use'
        else:
            block={'type':'text','text':''}; delta={'type':'text_delta','text':'Lab turn complete.'}; stop='end_turn'
        msg={'id':'msg_lab','type':'message','role':'assistant','model':req.get('model','m'),'content':[],'stop_reason':None,'stop_sequence':None,'usage':{'input_tokens':1,'output_tokens':1}}
        ev=[('message_start',{'message':msg}),('content_block_start',{'index':0,'content_block':block}),('content_block_delta',{'index':0,'delta':delta}),('content_block_stop',{'index':0}),('message_delta',{'delta':{'stop_reason':stop,'stop_sequence':None},'usage':{'output_tokens':1}}),('message_stop',{})]
        self.send_response(200); self.send_header('content-type','text/event-stream'); self.send_header('connection','close'); self.end_headers()
        for n,d in ev:
            d['type']=n; self.wfile.write(f'event: {n}\ndata: {json.dumps(d)}\n\n'.encode())
        self.wfile.flush(); self.close_connection=True
s=ThreadingHTTPServer(('127.0.0.1',0),H); open(sys.argv[2],'w').write(str(s.server_port)); s.serve_forever()
