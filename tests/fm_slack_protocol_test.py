#!/usr/bin/env python3
"""In-process unit tests for bin/fm_slack_protocol.py (zero subprocesses, zero mocks)."""
from __future__ import annotations

from contextlib import contextmanager
import io
import os
from pathlib import Path
import sys
import threading
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))


@contextmanager
def temp_env(**updates: str):
    saved = {k: os.environ.get(k) for k in updates}
    os.environ.update(updates)
    try:
        yield
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


HAS_INT_DIGIT_LIMIT_API = hasattr(sys, 'get_int_max_str_digits') and hasattr(sys, 'set_int_max_str_digits')


@contextmanager
def int_digit_limit(limit: int, *, runtime: object = sys):
    get_limit = getattr(runtime, 'get_int_max_str_digits', None)
    set_limit = getattr(runtime, 'set_int_max_str_digits', None)
    if get_limit is None or set_limit is None:
        yield None
        return
    saved = get_limit()
    set_limit(limit)
    try:
        yield limit
    finally:
        set_limit(saved)

from fm_slack import PlaneThread, SecretCollision, plane_env_scope, value_hits  # noqa: E402
from fm_slack_protocol import (  # noqa: E402
    CARD_LIMIT,
    FIXED_WAKE_TEXT,
    REQUEST_LABEL,
    SECOND_FOLLOWUP_REASON,
    WAKE_LIMIT,
    Out,
    classify_dm_message,
    classify_thread_reply,
    decode_card_signals,
    extract_card_replies,
    followup_wake_line,
    format_read_output,
    list_failed_requests,
    parse_plane_config,
    plan_wake_emission,
    post_fields,
    present,
    refuse_a_value_that_the_marker_holds,
    render_card,
    request_line_parts,
    sanitize_counted,
    second_followup_label,
    second_label,
)


class CardRenderingTest(unittest.TestCase):
    def render(self, reason, body=(), scopes=True, card=None, board_generated=None):
        row = {
            'id': 'release-call',
            'title': 'Release choice',
            'hold_reason': reason,
            'body_lines': list(body),
        }
        return render_card(
            row,
            card or {},
            board_generated=board_generated,
            identity='2026-10-01T00:00:00Z#0',
            scopes=('reactions:read', 'users:read') if scopes else (),
        )

    def test_four_parts_are_ordered_and_multiline(self):
        text = self.render(
            'Alternatives: Ship now skips approval.\n'
            'Brief: CI is green.\nRollout approval is pending.\n'
            'Recommendation: Wait for approval.\nIt avoids an unapproved rollout.\n'
            'Decision sought: Approve waiting?',
            ['Option 1: Wait (wait)', 'Option 2: Ship (ship)', 'Recommendation: ship', 'Evidence: /tmp/review.md'],
        ).text
        expected = (
            'Task: release-call\n'
            'Decision sought: Approve waiting?\n'
            'Brief description of issue: CI is green.\nRollout approval is pending.\n'
            'Recommendation and key reasons: Wait for approval.\nIt avoids an unapproved rollout.\n'
            'Alternatives considered: Ship now skips approval.\n'
            'Evidence: /tmp/review.md\nOptions:\n1. Wait (wait)\n2. Ship (ship)\n'
        )
        self.assertTrue(text.startswith(expected), text)
        self.assertEqual(text.count('release-call'), 1)
        self.assertNotIn('Question:', text)

    def test_labeled_body_and_long_brief_label(self):
        text = self.render(
            'Choose a rollout.',
            [
                'Brief description of issue: Rollout is pending.',
                'Alternatives: Immediate rollout skips approval.',
                'Decision sought: Wait?',
                'Recommendation: Wait because approval is missing.',
                'Option 1: Wait (wait)',
            ],
        ).text
        self.assertIn('Brief description of issue: Rollout is pending.\n', text)
        self.assertIn('Recommendation and key reasons: Wait because approval is missing.\nAlternatives considered:', text)
        self.assertLess(text.index('Decision sought:'), text.index('Brief description of issue:'))
        self.assertLess(text.index('Alternatives considered:'), text.index('Options:'))

    def test_legacy_without_placeholders(self):
        text = self.render('Choose a rollout.', ['Recommendation: none recorded', 'Evidence: not-a-path']).text
        self.assertIn('Task: release-call\nDecision: Release choice\nQuestion: Choose a rollout.\n', text)
        self.assertNotIn('none recorded', text)
        self.assertNotIn('Recommendation:', text)
        self.assertNotIn('Evidence:', text)
        self.assertIn('in this thread', text.splitlines()[-1])
        text = self.render('Choose a rollout.', ['Evidence: /tmp/review.md', 'PRIVATE_BODY_NOTES']).text
        self.assertIn('Evidence: /tmp/review.md\n', text)
        self.assertNotIn('PRIVATE_BODY_NOTES', text)

    def test_evidence_uses_first_valid_candidate(self):
        candidates = ('https://example.com/reason', 'https://example.com/pull/1', '/tmp/report.md', '/tmp/body.md')
        for structured in (False, True):
            for invalid in ('PR pending', 'https://bad url', None, 42):
                for first_valid in range(len(candidates) + 1):
                    with self.subTest(structured=structured, invalid=invalid, first_valid=first_valid):
                        values = [invalid if index < first_valid else value for index, value in enumerate(candidates)]
                        reason = 'Decision sought: Wait?' if structured else 'Choose a rollout.'
                        if isinstance(values[0], str):
                            reason += '\nEvidence: ' + values[0]
                        body = ['Evidence: ' + values[3]] if isinstance(values[3], str) else []
                        text = self.render(
                            reason,
                            body,
                            card={'pr_url': values[1], 'report_path': values[2]},
                            board_generated='2026-10-02T00:00:00Z',
                        ).text
                        shown = first_valid > 0 and isinstance(values[0], str)
                        if shown:
                            self.assertIn('Evidence: ' + values[0] + '\n', text)
                        if first_valid < len(candidates):
                            self.assertIn('Evidence: ' + candidates[first_valid] + '\n', text)
                        self.assertEqual(text.count('Evidence: '), shown + (first_valid < len(candidates)))

    def test_four_part_invalid_reason_evidence_is_plain_text(self):
        text = self.render(
            'Decision sought: Merge?\nBrief: Review passed.\nEvidence: see CI run 1234',
            ['Option 1: Merge (merge)'],
            card={'pr_url': 'https://example.com/pull/1'},
            board_generated='2026-10-02T00:00:00Z',
        ).text
        self.assertIn(
            'Brief description of issue: Review passed.\n'
            'Evidence: https://example.com/pull/1\nOptions:\n1. Merge (merge)\n'
            'Evidence: see CI run 1234\n',
            text,
        )
        self.assertEqual(text.count('see CI run 1234'), 1)

    def test_legacy_invalid_reason_evidence_stays_in_question(self):
        text = self.render(
            'Should we merge?\nEvidence: see CI run 1234',
            card={'pr_url': 'https://example.com/pull/1'},
            board_generated='2026-10-02T00:00:00Z',
        ).text
        self.assertIn(
            'Question: Should we merge?\nEvidence: see CI run 1234\n'
            'Evidence: https://example.com/pull/1\n',
            text,
        )
        self.assertEqual(text.count('see CI run 1234'), 1)

    def test_repeated_decision_sought_keeps_every_value_in_order(self):
        text = self.render('Decision sought: Merge PR 1?\nDecision sought: Merge PR 2?\nBrief: Both are green.').text
        self.assertIn('Decision sought: Merge PR 1?\nMerge PR 2?\nBrief description of issue: Both are green.\n', text)

    def test_legacy_repeated_recommendation_keeps_every_value_in_order(self):
        text = self.render('Choose a rollout.\nRecommendation: A first.\nRecommendation: B second.').text
        self.assertIn('Question: Choose a rollout.\nRecommendation: A first.\nB second.\n', text)
        self.assertEqual(text.count('A first.'), 1)

    def test_repeated_evidence_links_first_valid_and_shows_the_rest(self):
        for structured in (False, True):
            with self.subTest(structured=structured):
                lead = 'Decision sought: Merge?' if structured else 'Should we merge?'
                text = self.render(lead + '\nEvidence: see CI run 1234\nEvidence: /tmp/a.md\nEvidence: /tmp/b.md').text
                if structured:
                    self.assertIn(
                        'Decision sought: Merge?\nEvidence: /tmp/a.md\n'
                        'Evidence: see CI run 1234\nEvidence: /tmp/b.md\n',
                        text,
                    )
                else:
                    self.assertIn(
                        'Question: Should we merge?\nEvidence: see CI run 1234\n'
                        'Evidence: /tmp/b.md\nEvidence: /tmp/a.md\n',
                        text,
                    )
                for value in ('see CI run 1234', '/tmp/a.md', '/tmp/b.md'):
                    self.assertEqual(text.count(value), 1)

    def test_legacy_board_decide_keeps_removed_reason_and_board_lines_visible(self):
        text = self.render(
            'Should we merge?\nEvidence: /tmp/a.md\nEvidence: /tmp/b.md',
            card={'decide': 'Board question\nEvidence: /tmp/c.md\nRecommendation: Board rec.'},
            board_generated='2026-10-02T00:00:00Z',
        ).text
        self.assertIn(
            'Question: Board question\nEvidence: /tmp/a.md\n'
            'Evidence: /tmp/c.md\nRecommendation: Board rec.\nEvidence: /tmp/b.md\n'
            'Type your answer in this thread.',
            text,
        )
        for value in ('/tmp/a.md', '/tmp/b.md', '/tmp/c.md', 'Board rec.'):
            self.assertEqual(text.count(value), 1)

    def test_body_fields_do_not_include_unlabeled_prose(self):
        for structured in (False, True):
            for label in ('Decision sought', 'Brief', 'Recommendation', 'Alternatives', 'Evidence'):
                with self.subTest(structured=structured, label=label):
                    reason = 'Decision sought: Wait?' if structured else 'Choose a rollout.'
                    value = '/tmp/review.md' if label == 'Evidence' else 'Wait for approval.'
                    text = self.render(
                        reason,
                        [label + ': ' + value, 'PRIVATE_BODY_NOTES', '', 'MORE_PRIVATE_NOTES', 'Option 1: Wait (wait)'],
                    ).text
                    self.assertNotIn('PRIVATE', text)
                    if structured and label == 'Decision sought':
                        self.assertIn('Decision sought: Wait?\n', text)
                        self.assertNotIn(value, text)
                    elif structured or label in ('Decision sought', 'Recommendation', 'Evidence'):
                        self.assertIn(value, text)

    def test_partial_labels_preserve_legacy_question_and_title(self):
        text = self.render(
            'We need to decide the rollout.\nRecommendation: Wait for approval.',
            ['Brief: Approval is missing.', 'Alternatives: Shipping bypasses approval.'],
        ).text
        self.assertIn('Decision: Release choice\n', text)
        self.assertIn('Question: We need to decide the rollout.\n', text)
        self.assertIn('Recommendation: Wait for approval.\n', text)
        self.assertEqual(text.count('Wait for approval.'), 1)
        self.assertNotIn('Recommendation and key reasons:', text)
        text = self.render('We need to decide the rollout.\nRecommendation: none recorded').text
        self.assertIn('Decision: Release choice\nQuestion: We need to decide the rollout.\n', text)
        self.assertNotIn('none recorded', text)
        question = (
            'We need to decide the rollout.\nBrief: Approval is missing.\n'
            'The owner is away.\nAlternatives: Shipping bypasses approval.\n'
            'It risks a rollback.'
        )
        for card in (None, {'decide': question}):
            text = self.render(question + '\nRecommendation: Wait for approval.', card=card, board_generated='2026-10-02T00:00:00Z').text
            self.assertIn('Question: ' + question + '\n', text)
            self.assertEqual(text.count('Wait for approval.'), 1)

    def test_legacy_reason_options_stay_in_question_without_bindings(self):
        reason_options = 'Option 1: Ship (ship)\nOption 2: Wait (wait)'
        for body in ([], ['Option 1: Review (review)']):
            with self.subTest(body=body):
                rendered = self.render('Should we ship?\n' + reason_options, body)
                self.assertIn('Question: Should we ship?\n' + reason_options + '\n', rendered.text)
                self.assertEqual([option['value'] for option in rendered.options], ['review'] if body else [])
                self.assertEqual(rendered.text.count('Option 1: Ship (ship)'), 1)
                self.assertEqual(rendered.text.count('Option 2: Wait (wait)'), 1)
                self.assertEqual('Tap a number reaction' in rendered.text, bool(body))

    def test_four_part_reason_options_are_plain_text_without_bindings(self):
        reason_options = 'Option 1: Ship <now> (ship)\nOption 2: Wait (wait)'
        reason = (
            'Decision sought: Ship?\nBrief: Approval is pending.\n'
            'Recommendation: Wait for approval.\nAlternatives: Ship without approval.\n'
            + reason_options
        )
        for card in ({}, {'options': [{'value': 'review', 'label': 'Review'}]}):
            with self.subTest(card=card):
                rendered = self.render(reason, [], card=card, board_generated='2026-10-02T00:00:00Z')
                plain_options = 'Option 1: Ship &lt;now&gt; (ship)\nOption 2: Wait (wait)'
                self.assertIn(plain_options + '\n', rendered.text)
                self.assertLess(rendered.text.index('Alternatives considered:'), rendered.text.index(plain_options))
                self.assertLess(rendered.text.index(plain_options), rendered.text.index('in this thread.'))
                self.assertEqual([option['value'] for option in rendered.options], ['review'] if card else [])
                self.assertEqual(rendered.text.count('Option 1: Ship'), 1)
                self.assertEqual('Tap a number reaction' in rendered.text, bool(card))

    def test_four_part_unlabeled_reason_lines_are_plain_text(self):
        text = self.render(
            'PR #328 review gate; see report.\n'
            'Decision sought: Merge?\nBrief: Review passed.\n'
            'Option 1: Merge (merge)\nThe owner is away.',
        ).text
        self.assertIn('Decision sought: Merge?\nBrief description of issue: Review passed.\n', text)
        self.assertIn(
            'PR #328 review gate; see report.\nOption 1: Merge (merge)\n'
            'The owner is away.\nType your answer in this thread.',
            text,
        )
        self.assertEqual(text.count('PR #328 review gate'), 1)
        self.assertNotIn('Question:', text)

    def test_body_selected_four_part_shows_whole_unlabeled_reason(self):
        rendered = self.render(
            'Should we merge PR #328?\nCI is green.',
            ['Decision sought: Merge?', 'Option 1: Merge (merge)'],
        )
        self.assertIn(
            'Decision sought: Merge?\nOptions:\n1. Merge (merge)\n'
            'Should we merge PR #328?\nCI is green.\n',
            rendered.text,
        )
        self.assertEqual([option['value'] for option in rendered.options], ['merge'])
        self.assertNotIn('Question:', rendered.text)

    def test_footer_is_concise_and_scope_fault_stays_visible(self):
        for options in ([], ['Option 1: Wait (wait)']):
            for scopes in (False, True):
                with self.subTest(options=options, scopes=scopes):
                    text = self.render('Choose a rollout.', options, scopes).text
                    footer = text.splitlines()[5 if options else 3:]
                    self.assertEqual(len(footer), 1 + bool(options) + (not scopes))
                    self.assertIn('in this thread', footer[0])
                    self.assertEqual('number' in footer[0], bool(options))
                    self.assertEqual('reaction' in footer[0], bool(options) and scopes)
                    self.assertEqual('Missing reaction scope:' in text, not scopes)
                    self.assertNotIn('none recorded', text)

    def test_oversized_four_parts_keep_all_headings_options_and_footer(self):
        reason = '\n'.join(
            label + ': ' + '<&>' * 15000
            for label in ('Decision sought', 'Brief', 'Recommendation', 'Alternatives')
        )
        text = self.render(reason, ['Option 1: Wait (wait)', 'Evidence: https://example.com/review']).text
        self.assertLessEqual(len(text), CARD_LIMIT)
        for heading in (
            'Task:', 'Decision sought:', 'Brief description of issue:',
            'Recommendation and key reasons:', 'Alternatives considered:',
            'Evidence: https://example.com/review', 'Options:', '1. Wait (wait)',
        ):
            self.assertIn(heading, text)
        self.assertIn('in this thread', text.splitlines()[-2])
        self.assertNotRegex(text, r'&(?!amp;|lt;|gt;)')

    def test_stale_board_card_is_ignored(self):
        rendered = self.render(
            'Original question',
            card={'close': 'release', 'options': [{'value': 'a', 'label': 'A'}], 'recommend_value': 'a'},
            board_generated='2026-10-01T00:00:00Z',
        )
        self.assertEqual(rendered.options, [])
        self.assertEqual(rendered.close_mode, 'done')
        self.assertNotIn('Options:', rendered.text)

        fresh_card = self.render(
            'Original question',
            card={'close': 'release', 'options': [{'value': 'a', 'label': 'A'}], 'recommend_value': 'a'},
            board_generated='2026-10-02T00:00:00Z',
        )
        self.assertEqual(fresh_card.options, [{'value': 'a', 'label': 'A', 'hint': ''}])
        self.assertEqual(fresh_card.close_mode, 'release')


class ProtocolCoreTest(unittest.TestCase):
    def test_out_blocks_split_secret_and_redacts_diagnostics(self):
        stdout, stderr = io.StringIO(), io.StringIO()
        out = Out(stdout=stdout, stderr=stderr)
        with temp_env(SLACK_BOT_TOKEN='xoxb-secret-9999', SLACK_SIGNING_SECRET='sign-abc'):
            self.assertTrue(out.write('out', 'xoxb-'))
            self.assertFalse(out.write('out', 'secret-9999'))
            self.assertEqual(stdout.getvalue(), 'xoxb-')
            self.assertTrue(out.diagnostic('err', 'slack: refused: sign-abc'))
            self.assertEqual(stderr.getvalue(), 'slack: refused: [redacted]\n')

    def test_parse_plane_config_and_mode_refusals(self):
        cfg = parse_plane_config({})
        self.assertEqual((cfg.state, cfg.reason), ('off', 'unconfigured'))
        cfg = parse_plane_config({
            'SLACK_BOT_TOKEN': 'tok',
            'FM_SLACK_ALLOWED_AUTHORS': 'bad',
            'FM_SLACK_DM_USER': 'U0TESTOWNER',
        })
        self.assertEqual((cfg.state, cfg.reason), ('refused', 'allowlist_unparseable'))
        cfg = parse_plane_config({
            'SLACK_BOT_TOKEN': 'tok',
            'FM_SLACK_ALLOWED_AUTHORS': 'U0TESTOWNER',
            'FM_SLACK_DM_USER': 'bad',
        })
        self.assertEqual((cfg.state, cfg.reason), ('refused', 'missing_or_invalid_FM_SLACK_DM_USER'))
        cfg = parse_plane_config({
            'SLACK_BOT_TOKEN': 'tok',
            'FM_SLACK_ALLOWED_AUTHORS': 'U0TESTOWNER',
            'FM_SLACK_DM_USER': 'U0TESTOWNER',
            'FM_SLACK_POLL_MAX_ANSWERS': '201',
        })
        self.assertEqual((cfg.state, cfg.reason), ('refused', 'invalid_FM_SLACK_POLL_MAX_ANSWERS_1_to_200'))
        cfg = parse_plane_config({
            'SLACK_BOT_TOKEN': 'tok',
            'FM_SLACK_ALLOWED_AUTHORS': 'U0TESTOWNER,U0SECOND01',
            'FM_SLACK_DM_USER': 'U0TESTOWNER',
            'FM_SLACK_SECOND_USER': 'U0TESTOWNER',
            'FM_CHECK_EVENT_OUTPUT': '1',
        })
        self.assertEqual((cfg.state, cfg.second_user, cfg.second_reason, cfg.event_output), ('on', '', 'same_as_owner', True))

    def test_presentation_sanitization_and_wake_line_budget(self):
        with temp_env(SLACK_BOT_TOKEN='tok&sec', SLACK_SIGNING_SECRET='sign123'):
            raw = 'Check <https://example.com|doc> tok&amp;sec and sign123\nnext'
            whole, shown, replaced, _ = sanitize_counted(raw)
            self.assertTrue(replaced)
            self.assertNotIn('tok&sec', whole)
            self.assertNotIn('sign123', whole)
            self.assertNotIn('tok&sec', shown)
            self.assertEqual(present('see <https://a.test|here> &amp; &lt;ok&gt;')[0], 'see here (https://a.test) & <ok>')
            line, count, _ = request_line_parts('200.000100', 'U0TESTOWNER', 'x' * 600, flagged=True)
            self.assertLessEqual(len(line), WAKE_LIMIT)
            self.assertLess(count, 600)
            self.assertIn('; full: state/slack-watch/requests.jsonl#200.000100', line)
            self.assertIn(REQUEST_LABEL, line)

    def test_decode_card_signals_conflict_and_second_rejection(self):
        record = {
            'ts': '900.000001',
            'key': 'call-1',
            'reactions': True,
            'options': [{'value': 'ship', 'label': 'Ship'}, {'value': 'wait', 'label': 'Wait'}],
        }
        messages = [
            {'ts': '900.000001', 'user': 'UBOT000001', 'text': 'card'},
            {'ts': '900.000002', 'thread_ts': '900.000001', 'user': 'U0SYNTHSEC1', 'text': '1'},
            {'ts': '900.000003', 'thread_ts': '900.000001', 'user': 'U0TESTOWNER', 'text': '1'},
        ]
        reactions = [{'name': 'two', 'users': ['U0TESTOWNER']}]
        turn = decode_card_signals(
            record,
            messages,
            reactions,
            seen=set(),
            standing='live',
            team='T1',
            channel='D1',
            allowed_authors={'U0TESTOWNER'},
            is_human_reactor=lambda _: True,
            without_authority=lambda u: u == 'U0SYNTHSEC1',
        )
        self.assertEqual(turn.action, 'conflict')
        self.assertEqual(len(turn.second_rejections), 1)
        self.assertEqual(turn.second_rejections[0].reason, 'decision_held_for_captain_reply')
        self.assertIn('Remove the :two: reaction', turn.notice_text)

        closed_turn = decode_card_signals(
            record,
            messages,
            [],
            seen=set(),
            standing='closed',
            team='T1',
            channel='D1',
            allowed_authors={'U0TESTOWNER'},
            is_human_reactor=lambda _: True,
            without_authority=lambda u: u == 'U0SYNTHSEC1',
        )
        self.assertEqual(closed_turn.action, 'unmatched')
        self.assertEqual(len(closed_turn.unmatched_replies), 1)

    def test_classify_dm_message_thread_reply_and_read_formatting(self):
        req = classify_dm_message(
            {'ts': '2000.000100', 'user': 'U0TESTOWNER', 'text': 'hello'},
            owner_id='U0TESTOWNER',
            team='T1',
            channel='D1',
            second=False,
            allowed_authors={'U0TESTOWNER'},
        )
        self.assertIsNotNone(req)
        self.assertEqual(req['kind'], 'request')
        fu = classify_thread_reply(
            '2000.000100',
            {'ts': '2000.000200', 'thread_ts': '2000.000100', 'user': 'U0SYNTHSEC1', 'text': 'followup'},
            team='T1',
            channel='D2',
            second=True,
            second_user='U0SYNTHSEC1',
            window_user='U0SYNTHSEC1',
            owner_user='U0TESTOWNER',
            allowed_authors={'U0TESTOWNER'},
        )
        self.assertIsNotNone(fu)
        self.assertEqual(fu['reason'], SECOND_FOLLOWUP_REASON)
        self.assertIn(second_followup_label('U0SYNTHSEC1'), format_read_output(
            '2000.000100@U0SYNTHSEC1',
            '2000.000200',
            'follow-up',
            'U0SYNTHSEC1',
            'followup',
            [
                {'ts': '2000.000100', 'user': 'U0SYNTHSEC1', 'text': 'root'},
                {'ts': '2000.000150', 'thread_ts': '2000.000100', 'user': 'UBOT', 'text': 'ans', 'metadata': {'event_type': 'slack-watch'}},
            ],
            team='T1',
            channel='D2',
            second=True,
            second_user='U0SYNTHSEC1',
            owner_user='U0TESTOWNER',
            window_user='U0SYNTHSEC1',
            allowed_authors={'U0TESTOWNER'},
            read_mark=None,
            include_context=True,
        ))
        self.assertIn(second_followup_label('U0SYNTHSEC1'), followup_wake_line(fu))
        wake_req, _, _ = request_line_parts('2000.000100', 'U0SYNTHSEC1', req['shown'], label=second_label('U0SYNTHSEC1'))
        self.assertIn(second_label('U0SYNTHSEC1'), wake_req)

    def test_plan_wake_emission_and_failed_listing(self):
        lines = ['check: slack 1.1 - first', 'check: slack 1.2 - second']
        texts, owed, withheld = plan_wake_emission(
            lines,
            command='check',
            event_output=True,
            queued_notices=1,
            sent_out='',
            fit_line=lambda line, room: line[:room],
            places_for_second=lambda _: ['state/slack-watch/requests.jsonl'],
        )
        self.assertFalse(withheld)
        self.assertEqual(len(texts), 2)
        self.assertEqual(owed, lines)
        self.assertTrue(texts[0].startswith('fm-check-event '))
        self.assertTrue(texts[1].endswith('; +1 queued'))

        stderr = io.StringIO()
        out = Out(stdout=io.StringIO(), stderr=stderr)
        with temp_env(SLACK_SIGNING_SECRET='2000.000100'):
            list_failed_requests('check', ['2000.000100'], out)
        self.assertEqual(stderr.getvalue(), '')

    def test_fixed_wake_texts_refuse_secret_collision(self):
        for fixed in FIXED_WAKE_TEXT:
            if len(fixed.strip()) >= 8:
                with temp_env(SLACK_SIGNING_SECRET=fixed):
                    with self.assertRaises(SecretCollision):
                        refuse_a_value_that_the_marker_holds(FIXED_WAKE_TEXT)

    def test_numeric_settings_take_any_decimal_spelling_and_never_raise(self):
        on = {'SLACK_BOT_TOKEN': 'tok', 'FM_SLACK_ALLOWED_AUTHORS': 'U0TESTOWNER', 'FM_SLACK_DM_USER': 'U0TESTOWNER'}
        overlong = '9' * 5000
        limits = (4300, 0) if HAS_INT_DIGIT_LIMIT_API else (4300,)
        for limit in limits:
            with self.subTest(int_digit_limit=limit), int_digit_limit(limit) as active_limit:
                self.assertEqual(active_limit, limit if HAS_INT_DIGIT_LIMIT_API else None)
                limited = bool(active_limit) and len(overlong) > active_limit
                cfg = parse_plane_config({'FM_SLACK_POLL_MAX_ANSWERS': overlong, 'FM_CHECK_INTERVAL': overlong})
                expected_interval = 300.0 if limited else float('inf')
                self.assertEqual((cfg.state, cfg.reason, cfg.poll_interval), ('off', 'unconfigured', expected_interval))
                cfg = parse_plane_config(dict(on, FM_SLACK_POLL_MAX_ANSWERS=overlong, FM_CHECK_INTERVAL='\u00b2'))
                self.assertEqual((cfg.state, cfg.reason, cfg.poll_interval), ('refused', 'invalid_FM_SLACK_POLL_MAX_ANSWERS_1_to_200', 300.0))
        with int_digit_limit(4300, runtime=object()) as active_limit:
            self.assertIsNone(active_limit)
        cfg = parse_plane_config(dict(on, FM_SLACK_POLL_MAX_ANSWERS='\uff13', FM_CHECK_INTERVAL='\uff13'))
        self.assertEqual((cfg.state, cfg.answer_cap, cfg.poll_interval), ('on', 3, 3.0))
        for env in ({}, on):
            self.assertGreater(parse_plane_config(dict(env, FM_CHECK_INTERVAL='9' * 400)).poll_interval, 0)

    def test_an_overlong_numeric_reply_is_plain_text_and_keeps_the_earlier_refusal(self):
        record = {'ts': '900.1', 'options': [{'value': 'ship', 'label': 'Ship'}]}
        overlong = '9' * 5000
        messages = [
            {'ts': '900.2', 'user': 'U0SYNTHSEC1', 'text': '1'},
            {'ts': '900.3', 'user': 'U0TESTOWNER', 'text': overlong},
            {'ts': '900.4', 'user': 'U0TESTOWNER', 'text': '\uff11'},
        ]
        limits = (4300, 0) if HAS_INT_DIGIT_LIMIT_API else (4300,)
        for limit in limits:
            with self.subTest(int_digit_limit=limit), int_digit_limit(limit) as active_limit:
                self.assertEqual(active_limit, limit if HAS_INT_DIGIT_LIMIT_API else None)
                replies, rejections = extract_card_replies(
                    record, messages, seen=(), team='T1', channel='D1', allowed_authors={'U0TESTOWNER'},
                    without_authority=lambda user: user == 'U0SYNTHSEC1',
                )
                self.assertEqual([(r.reason, r.item, r.author) for r in rejections], [('decision_held_for_captain_reply', '900.2', 'U0SYNTHSEC1')])
                self.assertEqual([(r['ts'], r['answer'], r['label']) for r in replies], [('900.3', overlong, overlong), ('900.4', 'ship', 'Ship')])

    def test_concurrent_runs_judge_sinks_by_their_own_values_on_worker_threads_too(self):
        both = threading.Barrier(2, timeout=30)
        seen: dict[str, list[bool]] = {}

        def run(name: str, other: str) -> None:
            with plane_env_scope({'SLACK_BOT_TOKEN': 'xoxb-' + name}):
                both.wait()
                found: list[bool] = []
                worker = PlaneThread(target=lambda: found.extend([bool(value_hits('xoxb-' + name)), bool(value_hits('xoxb-' + other))]))
                worker.start()
                worker.join(30)
                seen[name] = [bool(value_hits('xoxb-' + name)), bool(value_hits('xoxb-' + other)), *found]

        with temp_env(SLACK_BOT_TOKEN='xoxb-process-wide'):
            runs = [threading.Thread(target=run, args=pair) for pair in (('first-run', 'second-run'), ('second-run', 'first-run'))]
            for thread in runs:
                thread.start()
            for thread in runs:
                thread.join(30)
            self.assertEqual(seen, {'first-run': [True, False, True, False], 'second-run': [True, False, True, False]})
            self.assertTrue(value_hits('xoxb-process-wide'))

    def test_a_run_and_its_late_worker_keep_the_values_the_run_started_with(self):
        env = {'SLACK_BOT_TOKEN': 'xoxb-first-run'}
        release = threading.Event()
        found: list[bool] = []

        def late() -> None:
            release.wait(30)
            found.extend([bool(value_hits('xoxb-first-run')), bool(value_hits('xoxb-later-run'))])

        with plane_env_scope(env) as bound:
            worker = PlaneThread(target=late)
            worker.start()
            env['SLACK_BOT_TOKEN'] = 'xoxb-later-run'
            self.assertEqual(bound['SLACK_BOT_TOKEN'], 'xoxb-first-run')
            self.assertEqual([bool(value_hits('xoxb-first-run')), bool(value_hits('xoxb-later-run'))], [True, False])
        release.set()
        worker.join(30)
        self.assertEqual(found, [True, False])

    def test_post_fields_clips_without_splitting_entity(self):
        fields = post_fields('ev:1', '&amp;' * 8000, '900.1', 'D1')
        self.assertLess(len(fields['text']), 39000)
        self.assertNotRegex(fields['text'], r'&(?!amp;|lt;|gt;)')


if __name__ == '__main__':
    unittest.main()
