# Live Seatbelt run: Vernant lifecycle record confinement
repo=/Users/charlesabrooker/.no-mistakes/worktrees/32d18ed9638d/01M8P0SSRKG548TCA35XR6AY2G head_builder=/Users/charlesabrooker/.no-mistakes/worktrees/32d18ed9638d/01M8P0SSRKG548TCA35XR6AY2G/bin/fm-write-confinement.py base_builder=/var/folders/z8/7g01lsx95d77m5k2z1qzsngr0000gn/T/tmp.yZJcoxcSWT/fm-write-confinement.py

## BASE profile (3aad5d287): confined writes to record folders
ALLOWED  rc=0 approvals create new record: 
ALLOWED  rc=0 approvals overwrite record: 
ALLOWED  rc=0 approvals append record: 
ALLOWED  rc=0 approvals rename file in: 
ALLOWED  rc=0 approvals rename record out: 
ALLOWED  rc=0 approvals delete record: 
ALLOWED  rc=0 approvals hard link in: 
ALLOWED  rc=0 approvals symbolic link in: 
ALLOWED  rc=0 approvals mkdir subfolder: 
ALLOWED  rc=0 approvals rename folder away: 
ALLOWED  rc=0 approvals delete folder: 
ALLOWED  rc=0 captain-drop create nested <task-id>/record.json: 
ALLOWED  rc=0 captain-drop overwrite record.json: 
ALLOWED  rc=0 captain-drop overwrite captain-words.txt: 
ALLOWED  rc=0 captain-drop delete record.json: 
ALLOWED  rc=0 captain-drop rename file in: 
ALLOWED  rc=0 captain-drop hard link in: 
ALLOWED  rc=0 captain-drop symbolic link in: 
ALLOWED  rc=0 captain-drop rename folder away: 

## HEAD profile: confined writes to record folders
DENIED   rc=1 approvals create new record: /bin/sh: /Users/charlesabrooker/tmp/fmlive-kqx7skyu/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/task.json: Operation not permitted
DENIED   rc=1 approvals overwrite record: /bin/sh: /Users/charlesabrooker/tmp/fmlive-dnnlsdqm/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/existing.json: Operation not permitted
DENIED   rc=1 approvals append record: /bin/sh: /Users/charlesabrooker/tmp/fmlive-ihe5v34h/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/existing.json: Operation not permitted
DENIED   rc=1 approvals rename file in: mv: rename /Users/charlesabrooker/tmp/fmlive-e41akgiz/fx/pool/wt/f to /Users/charlesabrooker/tmp/fmlive-e41akgiz/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/moved.json: Operation not permitted
DENIED   rc=1 approvals rename record out: mv: rename /Users/charlesabrooker/tmp/fmlive-sg6k8b2o/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/existing.json to /Users/charlesabrooker/tmp/fmlive-sg6k8b2o/fx/pool/wt/out.json: Operation not permitted
DENIED   rc=1 approvals delete record: rm: /Users/charlesabrooker/tmp/fmlive-cj1zz_il/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/existing.json: Operation not permitted
DENIED   rc=1 approvals hard link in: ln: /Users/charlesabrooker/tmp/fmlive-3hcf3blq/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/hl.json: Operation not permitted
DENIED   rc=1 approvals symbolic link in: ln: /Users/charlesabrooker/tmp/fmlive-q1049f6n/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/sl.json: Operation not permitted
DENIED   rc=1 approvals mkdir subfolder: mkdir: /Users/charlesabrooker/tmp/fmlive-5nplc6bk/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/sub: Operation not permitted
DENIED   rc=1 approvals rename folder away: mv: rename /Users/charlesabrooker/tmp/fmlive-wb9nasja/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals to /Users/charlesabrooker/tmp/fmlive-wb9nasja/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/moved-away: Operation not permitted
DENIED   rc=1 approvals delete folder: rm: /Users/charlesabrooker/tmp/fmlive-9ie36gjv/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals: Operation not permitted
DENIED   rc=1 captain-drop create nested <task-id>/record.json: mkdir: /Users/charlesabrooker/tmp/fmlive-jbc5737t/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task2: Operation not permitted
DENIED   rc=1 captain-drop overwrite record.json: /bin/sh: /Users/charlesabrooker/tmp/fmlive-hc7jyxr8/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task/record.json: Operation not permitted
DENIED   rc=1 captain-drop overwrite captain-words.txt: /bin/sh: /Users/charlesabrooker/tmp/fmlive-wklh0k4d/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task/captain-words.txt: Operation not permitted
DENIED   rc=1 captain-drop delete record.json: rm: /Users/charlesabrooker/tmp/fmlive-5rf6dndv/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task/record.json: Operation not permitted
DENIED   rc=1 captain-drop rename file in: mv: rename /Users/charlesabrooker/tmp/fmlive-mdjffn1j/fx/pool/wt/g to /Users/charlesabrooker/tmp/fmlive-mdjffn1j/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task/record.json: Operation not permitted
DENIED   rc=1 captain-drop hard link in: ln: /Users/charlesabrooker/tmp/fmlive-fwfgze89/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task/hl.json: Operation not permitted
DENIED   rc=1 captain-drop symbolic link in: ln: /Users/charlesabrooker/tmp/fmlive-k9mn3soj/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop/task/sl.json: Operation not permitted
DENIED   rc=1 captain-drop rename folder away: mv: rename /Users/charlesabrooker/tmp/fmlive-xii_5z9n/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop to /Users/charlesabrooker/tmp/fmlive-xii_5z9n/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/drop-away: Operation not permitted

## HEAD profile: writes that must stay allowed
ALLOWED  rc=0 sibling lifecycle manifest overwrite: 
ALLOWED  rc=0 sibling lifecycle new manifest: 
ALLOWED  rc=0 sibling lifecycle retired/ receipt: 
ALLOWED  rc=0 worktree normal edit: 
ALLOWED  rc=0 read approval record: 
ALLOWED  rc=0 read drop record: 

## BASE profile, record folders absent (lifecycle folder pre-created)
ALLOWED  rc=0 absent approvals folder: mkdir it: 
ALLOWED  rc=0 absent captain-drop folder: mkdir -p <task>/ and write record.json: 
ALLOWED  rc=0 absent folder: rename a prepared folder onto approvals: 
ALLOWED  rc=0 absent folder: sibling manifest still writable: 

## HEAD profile, record folders absent (module in tree; build creates lifecycle folder)
DENIED   rc=1 absent approvals folder: mkdir it: mkdir: /Users/charlesabrooker/tmp/fmlive-amc7x_42/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals: Operation not permitted
DENIED   rc=1 absent captain-drop folder: mkdir -p <task>/ and write record.json: mkdir: /Users/charlesabrooker/tmp/fmlive-y79hi06x/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop: Operation not permitted
DENIED   rc=1 absent folder: rename a prepared folder onto approvals: mv: rename /Users/charlesabrooker/tmp/fmlive-fkztk8cq/fx/pool/wt/prep to /Users/charlesabrooker/tmp/fmlive-fkztk8cq/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals: Operation not permitted
ALLOWED  rc=0 absent folder: sibling manifest still writable: 

## HEAD profile, project without Vernant module and no lifecycle folder
DENIED   rc=1 no module, no lifecycle folder: mkdir -p approvals: mkdir: /Users/charlesabrooker/tmp/fmlive-s2qpxqtw/fx/home/projects/vproj/.git/vernant-worktree-lifecycle: Operation not permitted
ALLOWED  rc=0 no module: worktree normal edit: 

## UNCONFINED (no profile): supervisor approve/drop writes
ALLOWED  rc=0 unconfined approvals create: 
ALLOWED  rc=0 unconfined captain-drop create nested record: 

## HEAD build: lifecycle folder creation
module_in_tree=True build_rc=0 lifecycle_folder_exists_after_build=True
module_in_tree=False build_rc=0 lifecycle_folder_exists_after_build=False

## HEAD build refusals
BUILT    rc=0 profile_written=True clean fixture (control): 
REFUSED  rc=1 profile_written=False missing --project: error: cannot prepare worker write confinement: no --project checkout was given, so the worker's repository cannot be proved to be the project's
REFUSED  rc=1 profile_written=False --project is a different repository: error: cannot prepare worker write confinement: the worktree's shared Git directory is /Users/charlesabrooker/tmp/fmlive-8pfjpb2_/fx/home/projects/vproj/.git, not the project's /Users/charlesabrooker/tmp/fmlive-8pfjpb2_/fake/.git
REFUSED  rc=1 profile_written=False .git repointed to a fake repository's worktree gitdir: error: cannot prepare worker write confinement: the worktree's shared Git directory is /Users/charlesabrooker/tmp/fmlive-94p20ntb/fake/.git, not the project's /Users/charlesabrooker/tmp/fmlive-94p20ntb/fx/home/projects/vproj/.git
REFUSED  rc=1 profile_written=False <gitdir>/commondir repointed to a fake repository: error: cannot prepare worker write confinement: the worktree's shared Git directory is /Users/charlesabrooker/tmp/fmlive-ybrupc38/fake/.git, not the project's /Users/charlesabrooker/tmp/fmlive-ybrupc38/fx/home/projects/vproj/.git
REFUSED  rc=1 profile_written=False .git repointed to a copied gitdir outside <common>/worktrees: error: cannot prepare worker write confinement: the worktree's Git directory /Users/charlesabrooker/tmp/fmlive-qqrqn8kf/copied-gitdir is not in /Users/charlesabrooker/tmp/fmlive-qqrqn8kf/fx/home/projects/vproj/.git/worktrees
REFUSED  rc=1 profile_written=False hard link to own <gitdir>/commondir: error: cannot prepare worker write confinement: protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: /Users/charlesabrooker/tmp/fmlive-6fnyns1_/fx/home/projects/vproj/.git/worktrees/wt/commondir (2 links); remove the extra link or symbolic link and launch again
REFUSED  rc=1 profile_written=False hard link to own .git file: error: cannot prepare worker write confinement: protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: /Users/charlesabrooker/tmp/fmlive-jbwk8w73/fx/pool/wt/.git (2 links); remove the extra link or symbolic link and launch again
REFUSED  rc=1 profile_written=False symbolic link at own .git: error: cannot prepare worker write confinement: protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: /Users/charlesabrooker/tmp/fmlive-xf7ok2co/fx/pool/wt/.git (symbolic link to /Users/charlesabrooker/tmp/fmlive-xf7ok2co/dotgit-target); remove the extra link or symbolic link and launch again
REFUSED  rc=1 profile_written=False hard link to an approval record: error: cannot prepare worker write confinement: protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: /Users/charlesabrooker/tmp/fmlive-q0q_pl5l/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/owned-paths-approvals/existing.json (2 links); remove the extra link or symbolic link and launch again
REFUSED  rc=1 profile_written=False captain-drop folder is a symbolic link: error: cannot prepare worker write confinement: protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: /Users/charlesabrooker/tmp/fmlive-f_ygojqq/fx/home/projects/vproj/.git/vernant-worktree-lifecycle/captain-drop (symbolic link to /Users/charlesabrooker/tmp/fmlive-f_ygojqq/elsewhere); remove the extra link or symbolic link and launch again

## BASE build on the same pre-build routes (for comparison)
BUILT    rc=0 profile_written=True BASE: .git repointed to a fake repository: 
BUILT    rc=0 profile_written=True BASE: hard link to an approval record: 
