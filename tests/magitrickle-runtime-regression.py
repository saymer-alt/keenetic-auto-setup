#!/usr/bin/env python3
"""Issue #427: MagiTrickle post-install runtime health gate regression.

FIELD KN-3811: the installer reported 'MagiTrickle installed and started'
because the init script printed 'done' while the magitrickled daemon was
actually absent. The gate must derive RUNNING/STOPPED/UNKNOWN from the real
process table with a bounded wait and never issue a second start: upstream
S99magitrickle start returns success before the daemon exists during early
boot (uptime <= 300 keeps an unmanaged 'startup_loop &' retrying every 5 s),
so an automatic retry would race that background starter and can create
duplicate startup loops. Every outcome is reported and the final checkpoint
re-reads the live state; success is claimed only with a confirmed process.
Process identity only - never DNS/Netfilter functional health (the read-only
Doctor owns that distinction).

The MAGITRICKLE RUNTIME STATE block is extracted from install.sh (production
logic, not a reimplementation) and exercised under every available shell
(dash, BusyBox ash) with stubbed pidof/init-script/decision helpers and real
/proc fixtures where the OS provides them.
"""
from pathlib import Path
import os
import shutil
import subprocess
import shlex
import tempfile

ROOT = Path(__file__).resolve().parents[1]
INSTALL = ROOT / 'install.sh'


def source():
    return INSTALL.read_text()


def block(text):
    return text[text.index('# BEGIN MAGITRICKLE RUNTIME STATE v1'):
                text.index('# END MAGITRICKLE RUNTIME STATE v1')]


def shells():
    out = []
    for path in ("/bin/sh", "/bin/dash", "/bin/busybox"):
        if os.path.exists(path):
            if path == "/bin/busybox":
                out.append(["/bin/busybox", "sh"])
            else:
                out.append([path])
    if not out:
        sh = shutil.which("sh")
        if sh:
            out.append([sh])
    return out


def run(shell, script, expected=0):
    p = subprocess.run(shell, input=script, text=True, capture_output=True, timeout=60)
    assert p.returncode == expected, (shell, expected, p.returncode, p.stdout, p.stderr)
    return p.stdout


def main():
    text = source()
    marker = block(text)
    # FIELD #427 acceptance: the unconditional success claim is gone; the
    # final checkpoint reports the explicit diagnostic codes.
    assert 'log "MagiTrickle installed and started"' not in text, \
        'unconditional MagiTrickle success claim must be replaced by confirmed-runtime reporting'
    for needle in (
        'MT_RUNTIME_STOPPED', 'MT_RUNTIME_UNKNOWN', 'MT_RUNTIME_ASYNC',
        'MT_LISTENER_MISSING',
        'process check only, not DNS/Netfilter functional health',
    ):
        assert needle in text, needle
    # FIELD #427 owner review: the runtime gate must never reference or
    # invoke the init script - exactly one managed start happens outside the
    # gate, and the retired managed-recovery codes must not return.
    assert 'MT_INIT_SCRIPT' not in marker, \
        'the runtime gate must never reference or invoke the MagiTrickle init script'
    assert 'MT_RUNTIME_RECOVERY' not in text, \
        'automatic second start was removed; recovery codes must not return'
    # The final checkpoint must re-read the live process state instead of
    # caching the post-start verdict (the daemon may appear between checks).
    assert 'if mt_runtime_state; then' in text[text.index('# END MAGITRICKLE RUNTIME STATE v1'):]
    # FIELD #427 final review: the MT_RUNTIME_STOPPED checkpoint advice must
    # stay read-only. An unguarded "start manually" recommendation is unsafe
    # while the upstream early-boot startup loop may still be active
    # (uptime <= 300 keeps an unmanaged 'startup_loop &' retrying every 5 s):
    # a user following it could create a duplicate loop with no code change.
    # A manual start may appear only inside the explicit after-300s guard.
    _cp_start = text.index('MT_RUNTIME_STOPPED: magitrickled is not running at the final checkpoint')
    _cp = text[_cp_start:text.index('MT_RUNTIME_UNKNOWN', _cp_start)]
    _stopped = [ln for ln in _cp.splitlines() if 'MT_RUNTIME_STOPPED' in ln]
    assert len(_stopped) == 1, 'expected exactly one MT_RUNTIME_STOPPED checkpoint warning'
    for anti in ('start manually', 'S99magitrickle start'):
        assert anti not in _stopped[0], \
            'unguarded manual-start advice must not return to MT_RUNTIME_STOPPED: %s' % anti
    for needle in ('pidof magitrickled', '/proc/uptime', 'Doctor'):
        assert needle in _stopped[0], \
            'MT_RUNTIME_STOPPED must advise the read-only check %s first' % needle
    for needle in ('do not', 'startup loop', 'duplicate',
                   'even after 300 s', 'no startup loop is running'):
        assert needle in _cp, \
            'checkpoint must keep the guarded manual-start explanation: %s' % needle
    # KAS1811-04A: the final checkpoint must use the same mode-aware DNS
    # decision as the post-start gate. It must not fall back to an
    # unconditional listener check (which falsely warns in nfqueue mode),
    # while the process/UNKNOWN branches stay in place.
    _final_start = text.index('# MagiTrickle\nif opkg list-installed')
    _final_end = text.index('# S00ubifs', _final_start)
    _final_mt = text[_final_start:_final_end]
    assert 'mt_final_dns_check' in _final_mt, \
        'final MagiTrickle checkpoint must call the mode-aware DNS check'
    assert 'if magitrickle_dns_listening' not in _final_mt, \
        'final checkpoint must not unconditionally require a DNS listener'
    assert 'if mt_runtime_state; then' in _final_mt
    assert 'MT_RUNTIME_STOPPED' in _final_mt and 'MT_RUNTIME_UNKNOWN' in _final_mt, \
        'final checkpoint must preserve process STOPPED/UNKNOWN handling'
    count = 0
    shells_list = shells()
    assert shells_list, 'no POSIX shell found to run the regression'

    def check(label, script, expected=0, must=None, absent=None):
        nonlocal count
        for shell in shells_list:
            out = run(shell, script, expected)
            for needle in (must or []):
                assert needle in out, (shell, label, needle, out)
            for anti in (absent or []):
                assert anti not in out, (shell, label, anti, out)
            count += 1
        print('PASS', label, flush=True)

    base = marker + '\n'

    # mt_runtime_state contract: 0 running, 1 stopped, 2 unknown. Empty or
    # non-numeric pidof output is unknown, never absence.
    for output, rc, want in [('123', 0, 0), ('123 456', 0, 0), ('', 1, 1),
                             ('', 0, 2), ('garbage', 0, 2), ('0', 0, 2),
                             ('12 34x', 0, 2), ('   ', 0, 2)]:
        check('pidof %r rc=%d -> %d' % (output, rc, want),
              base + 'pidof() { echo "%s"; return %d; }\nmt_runtime_state\n' % (output, rc), want)

    # /proc fallback (no pidof): restricted views are unknown, absence is
    # proven only against a positively inspectable proc (kernel-thread PID 1
    # executes no userspace ELF, so absence is positively inspectable).
    with tempfile.TemporaryDirectory(prefix='mt-runtime-') as directory:
        lab = Path(directory)
        proc = lab / 'proc'; proc.mkdir()
        (proc / '1').mkdir()
        (proc / 'self').mkdir()
        (proc / 'self/stat').write_text('self\n')
        (proc / '1/stat').write_text('1 (kernel) S 0 0 0 0 0 2097152 0\n')
        (proc / 'mounts').write_text('proc /proc proc rw 0 0\n')
        h = marker.replace('command -v pidof', 'false').replace('/proc/', str(proc) + '/')
        check('no pidof, proven stopped', h + '\nmt_runtime_state\n', 1)
        (proc / 'mounts').write_text('proc /proc proc rw,hidepid=2 0 0\n')
        check('no pidof, hidepid view -> unknown', h + '\nmt_runtime_state\n', 2)
        (proc / 'mounts').write_text('proc /proc proc rw 0 0\n')
        (proc / '1' / 'stat').unlink()
        (proc / '1').rmdir()
        check('no pidof, restricted proc view -> unknown', h + '\nmt_runtime_state\n', 2)
        (proc / '1').mkdir()
        (proc / '1' / 'stat').write_text('1 (kernel) S 0 0 0 0 0 2097152 0\n')
        # A stable daemon fixture: the shell interpreter loop keeps the copy
        # alive, so /proc/<pid>/exe stays the lab binary named magitrickled.
        exe = lab / 'magitrickled'
        shutil.copy2('/bin/sh', exe)
        children = []
        try:
            child = subprocess.Popen(
                ['magitrickled', '-c', 'while :; do sleep 60; done'],
                executable=str(exe))
            children.append(child)
            daemon_pointer = proc / str(child.pid)
            daemon_pointer.symlink_to('/proc/%d' % child.pid)
            check('no pidof, real daemon via exe/comm', h + '\nmt_runtime_state\n', 0)
            # A different process may be unreadable to a restricted user.
            # Its unknown identity must not override a positively identified
            # magitrickled; this is the independent QA BB-MT-2 regression.
            foreign = proc / '999999'
            foreign.mkdir()
            (foreign / 'stat').write_text('999999 (other) S 0 0 0 0 0 0 0\n')
            check('no pidof, daemon wins over unrelated unknown proc',
                  h + '\nmt_runtime_state\n', 0)
            # Without the positively identified daemon, the SAME uncertain
            # foreign entry must remain UNKNOWN, never falsely STOPPED.
            daemon_pointer.unlink()
            check('no pidof, foreign uninspectable -> unknown (no daemon)',
                  h + '\nmt_runtime_state\n', 2)
        finally:
            for child in children:
                child.kill()
                child.wait()

    # Bounded wait: immediate, delayed start (the normal startup race),
    # persistent stop and persistent unknown; sleeps are stubbed.
    stub_wait = base + 'sleep() { :; }\n'
    check('wait: immediate running',
          stub_wait + 'mt_runtime_state() { return 0; }\nmt_wait_runtime\n', 0)
    check('wait: delayed start (proven-stop probes then running)',
          stub_wait + 'n=0\nmt_runtime_state() { n=$((n+1)); [ "$n" -ge 3 ] && return 0; return 1; }\nmt_wait_runtime\n', 0)
    check('wait: persistent stop',
          stub_wait + 'mt_runtime_state() { return 1; }\nmt_wait_runtime\n', 1)
    check('wait: persistent unknown',
          stub_wait + 'mt_runtime_state() { return 2; }\nmt_wait_runtime\n', 2)

    # Effective DNS proxy port from the MagiTrickle config; package default
    # 3553 as fallback, non-numeric values never override it.
    check('dns port: default without config',
          base + 'magitrickle_dns_port\necho "$_mt_dns_port"\n', 0, must=['3553'])
    with tempfile.TemporaryDirectory(prefix='mt-cfg-') as directory:
        cfg = Path(directory) / 'config.yaml'
        cfg.write_text('application:\n  dnsProxy:\n    port: 9001\n  httpWeb:\n    port: 8080\n')
        check('dns port: effective config value',
              base + 'MT_CFG_PATH=%s\nmagitrickle_dns_port\necho "$_mt_dns_port"\n' % cfg,
              0, must=['9001'])
        cfg.write_text('application:\n  dnsProxy:\n    port: notanumber\n')
        check('dns port: non-numeric falls back to 3553',
              base + 'MT_CFG_PATH=%s\nmagitrickle_dns_port\necho "$_mt_dns_port"\n' % cfg,
              0, must=['3553'])

    # Listener detection with PATH shims: netstat, ss fallback, no tool.
    with tempfile.TemporaryDirectory(prefix='mt-shim-') as directory:
        shim = Path(directory)
        (shim / 'netstat-match').mkdir()
        (shim / 'netstat-match' / 'netstat').write_text(
            '#!/bin/sh\nprintf \'tcp 0 0 127.0.0.1:3553 0.0.0.0:* LISTEN\\n\'\n')
        os.chmod(shim / 'netstat-match' / 'netstat', 0o755)
        (shim / 'netstat-empty').mkdir()
        (shim / 'netstat-empty' / 'netstat').write_text('#!/bin/sh\nprintf \'tcp 0 0 127.0.0.1:9999 0.0.0.0:* LISTEN\\n\'\n')
        os.chmod(shim / 'netstat-empty' / 'netstat', 0o755)
        (shim / 'ss-only').mkdir()
        (shim / 'ss-only' / 'ss').write_text(
            '#!/bin/sh\nprintf \'LISTEN 0 128 127.0.0.1:3553 0.0.0.0:*\\n\'\n')
        os.chmod(shim / 'ss-only' / 'ss', 0o755)
        # The ss-fallback branch must be exercised with netstat truly absent:
        # a shim-only PATH (fake ss + a copy of the real grep), because the
        # runner image may ship a real netstat that would hijack the branch.
        shutil.copy2(shutil.which('grep'), shim / 'ss-only' / 'grep')
        check('listener: netstat match',
              base + 'PATH=%s:$PATH\n_mt_dns_port=3553\nmagitrickle_dns_listening\n' % (shim / 'netstat-match'), 0)
        check('listener: netstat no match',
              base + 'PATH=%s:$PATH\n_mt_dns_port=3553\nmagitrickle_dns_listening\n' % (shim / 'netstat-empty'), 1)
        check('listener: ss fallback (netstat absent)',
              base + 'PATH=%s\n_mt_dns_port=3553\nmagitrickle_dns_listening\n' % (shim / 'ss-only'), 0)
        check('listener: no tool -> skip(2)',
              base + 'PATH=/nonexistent-mt-shim\n_mt_dns_port=3553\nmagitrickle_dns_listening\n', 2)

    # NFQUEUE evidence must be complete: chain definition, NFQUEUE target
    # with the configured queue number, and a jump into the chain. A bare or
    # residual chain is not effective interception.
    for label, dump, want in (
            ('full chain+target+jump', '-N MT_DNSQ\n-A POSTROUTING -p udp --dport 53 -j MT_DNSQ\n-A MT_DNSQ -j NFQUEUE --queue-num 3553 --queue-bypass\n', 0),
            ('empty chain with jump', '-N MT_DNSQ\n-A POSTROUTING -j MT_DNSQ\n', 1),
            ('target without jump', '-N MT_DNSQ\n-A MT_DNSQ -j NFQUEUE --queue-num 3553\n', 1),
            ('wrong queue number', '-N MT_DNSQ\n-A POSTROUTING -j MT_DNSQ\n-A MT_DNSQ -j NFQUEUE --queue-num 3554\n', 1),
            ('residual lookalike chain', '-N MT_DNSQ2\n', 1),
            ('iptables unreadable', '', 2)):
        if label == 'iptables unreadable':
            script = base + 'iptables() { return 1; }\nMT_CHAIN=MT_\nMT_NFQ_NUM=3553\nmagitrickle_dnsq_observed\necho "rc=$?"\n'
        else:
            script = (base + 'iptables() { printf %s ' + shlex.quote(dump) +
                      '; }\nMT_CHAIN=MT_\nMT_NFQ_NUM=3553\n'
                      'magitrickle_dnsq_observed\necho "rc=$?"\n')
        check('dnsq evidence: %s' % label, script, 0, must=['rc=%d' % want])

    # Upstream 0.9.0 loads a legacy config into DefaultAppConfig, so a missing
    # mode becomes auto and a missing nfqueue keeps queueNum 3553. 0.8.x has
    # no mode and remains proxy-only.
    with tempfile.TemporaryDirectory(prefix='mt-oldcfg-') as directory:
        cfg = Path(directory) / 'config.yaml'
        cfg.write_text('app:\n  dnsProxy:\n    host:\n      port: 3553\n')
        for ver, mode in (('0.8.2-2', 'proxy'), ('0.9.0-1', 'auto')):
            check('legacy config MT %s -> %s' % (ver, mode),
                  base + 'MT_PKG_VER=%s\nMT_CFG_PATH=%s\nmagitrickle_dns_config\necho "mode=$MT_DNS_MODE nfq=$MT_NFQ_NUM"\n' % (ver, cfg),
                  0, must=['mode=%s nfq=3553' % mode])

    # Post-start confirmation: every outcome reported, no second start ever.
    # The single managed start is simulated once in the prelude (the init
    # fixture counts its invocations, reset per scenario), so every scenario
    # asserts calls=1 - exactly ONE total init start, zero additional - and
    # the success claim appears only with a confirmed process. The listener
    # decision is stubbed directly (the real tool detection is covered above).
    with tempfile.TemporaryDirectory(prefix='mt-confirm-') as directory:
        lab = Path(directory)
        init = lab / 'S99magitrickle'
        init.write_text('#!/bin/sh\necho start >> "%s/calls.log"\nexit 0\n' % lab)
        os.chmod(init, 0o755)
        calls = 'printf \'calls=%%s\\n\' "$(cat "%s/calls.log" 2>/dev/null | wc -l)"\n' % lab
        prelude = base + 'log() { echo "[setup] $1"; }\nwarn() { echo "[WARN] $1"; }\nsleep() { :; }\n_mt_dns_port=3553\nrm -f "%s/calls.log"\n"%s" start >/dev/null 2>&1\n' % (lab, init)

        check('confirm: running + listener confirmed, zero additional starts',
              prelude + 'mt_wait_runtime() { return 0; }\nmagitrickle_dns_listening() { return 0; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['installed and started', 'DNS listener on port 3553 confirmed', 'calls=1'],
              absent=['MT_RUNTIME_STOPPED', 'MT_RUNTIME_ASYNC'])
        check('confirm: running but listener missing -> explicit warn, no restart',
              prelude + 'mt_wait_runtime() { return 0; }\nmagitrickle_dns_listening() { return 1; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['MT_LISTENER_MISSING', 'calls=1'],
              absent=['installed and started (magitrickled running, DNS listener'])
        check('confirm: running, listener tool unavailable -> honest log',
              prelude + 'mt_wait_runtime() { return 0; }\nmagitrickle_dns_listening() { return 2; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['listener check unavailable', 'calls=1'])
        check('confirm: init success, process absent -> async warning, no second start',
              prelude + 'mt_wait_runtime() { return 1; }\nmt_confirm_after_start; _mt_rc=$?; echo "rc=$_mt_rc"\n' + calls + 'exit "$_mt_rc"\n',
              1, must=['MT_RUNTIME_STOPPED', 'MT_RUNTIME_ASYNC', 'calls=1'],
              absent=['installed and started', 'MT_RUNTIME_RECOVERY'])
        check('confirm: process appears during the bounded wait -> RUNNING reported honestly',
              prelude + 'n=0\nmt_runtime_state() { n=$((n+1)); [ "$n" -ge 3 ] && return 0; return 1; }\nmagitrickle_dns_listening() { return 0; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['installed and started', 'calls=1'],
              absent=['MT_RUNTIME_STOPPED', 'MT_RUNTIME_ASYNC'])
        check('confirm: unknown state, read-only, no restart',
              prelude + 'mt_wait_runtime() { return 2; }\nmt_confirm_after_start; _mt_rc=$?; echo "rc=$_mt_rc"\n' + calls + 'exit "$_mt_rc"\n',
              2, must=['MT_RUNTIME_UNKNOWN', 'calls=1'],
              absent=['MT_RUNTIME_RECOVERY', 'MT_RUNTIME_ASYNC'])
        check('confirm: repeat gate invocation (repeat install) still zero additional starts',
              prelude + 'mt_wait_runtime() { return 1; }\nmt_confirm_after_start || true\nmt_confirm_after_start || true\n' + calls,
              0, must=['MT_RUNTIME_STOPPED', 'MT_RUNTIME_ASYNC', 'calls=1'],
              absent=['installed and started'])

        # MagiTrickle 0.9.0: mode nfqueue has no DNS proxy listener and no
        # DNAT; the 3553 value is the NFQUEUE number. A missing listener is
        # expected and must not be reported as a failure. mode auto uses the
        # same rule evidence to decide which mechanism is actually active.
        cfg_nfq = lab / 'config-nfq.yaml'
        cfg_nfq.write_text(
            'app:\n'
            '  dnsProxy:\n'
            '    mode: nfqueue\n'
            '    nfqueue:\n'
            '      queueNum: 3553\n'
            '    host:\n'
            '      port: 3553\n')
        cfg_auto = lab / 'config-auto.yaml'
        cfg_auto.write_text(
            'app:\n'
            '  dnsProxy:\n'
            '    mode: auto\n'
            '    nfqueue:\n'
            '      queueNum: 3553\n'
            '    host:\n'
            '      port: 3553\n')
        cfg_proxy = lab / 'config-proxy.yaml'
        cfg_proxy.write_text(
            'app:\n'
            '  dnsProxy:\n'
            '    mode: proxy\n'
            '    host:\n'
            '      port: 3553\n')
        prelude_nfq = prelude + 'MT_CFG_PATH=%s\n' % cfg_nfq
        prelude_auto = prelude + 'MT_CFG_PATH=%s\n' % cfg_auto
        prelude_proxy = prelude + 'MT_CFG_PATH=%s\n' % cfg_proxy

        check('confirm: explicit nfqueue mode does not require a listener',
              prelude_nfq + 'mt_wait_runtime() { return 0; }\nmagitrickle_dnsq_observed() { return 0; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['nfqueue', 'calls=1'],
              absent=['MT_LISTENER_MISSING', 'DNS proxy port 3553 is not listening'])
        check('confirm: auto mode with DNSQ rules treats nfqueue as effective',
              prelude_auto + 'mt_wait_runtime() { return 0; }\nmagitrickle_dnsq_observed() { return 0; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['nfqueue', 'calls=1'],
              absent=['MT_LISTENER_MISSING', 'DNS proxy port 3553 is not listening'])
        check('confirm: auto mode without DNSQ or listener is UNKNOWN, not proxy failure',
              prelude_auto + 'mt_wait_runtime() { return 0; }\nmagitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['MT_DNS_MODE_UNKNOWN', 'calls=1'],
              absent=['MT_LISTENER_MISSING'])
        check('confirm: explicit proxy still requires the listener',
              prelude_proxy + 'mt_wait_runtime() { return 0; }\nmagitrickle_dns_listening() { return 1; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['MT_LISTENER_MISSING', 'calls=1'],
              absent=['installed and started (magitrickled running, DNS listener'])

        cfg_proxy_remap = lab / 'config-proxy-remap.yaml'
        cfg_proxy_remap.write_text(
            'app:\n'
            '  dnsProxy:\n'
            '    mode: proxy\n'
            '    host:\n'
            '      port: 3553\n'
            '    disableRemap53: true\n')
        prelude_proxy_remap = prelude + 'MT_CFG_PATH=%s\n' % cfg_proxy_remap

        check('confirm: disableRemap53=true uses the listener and does not expect DNAT',
              prelude_proxy_remap + 'mt_wait_runtime() { return 0; }\nmagitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 0; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['disableRemap53=true', 'DNS listener on port 3553 confirmed', 'calls=1'],
              absent=['bypassing', 'MT_LISTENER_MISSING'])
        check('confirm: disableRemap53=true with listener down warns about the listener, not DNAT',
              prelude_proxy_remap + 'mt_wait_runtime() { return 0; }\nmagitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['MT_LISTENER_MISSING', 'DNAT is intentionally off', 'calls=1'],
              absent=['bypassing'])
        check('confirm: configured nfqueue with incomplete DNSQ evidence is not confirmed',
              prelude_nfq + 'mt_wait_runtime() { return 0; }\nmagitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_confirm_after_start; echo "rc=$?"\n' + calls,
              0, must=['MT_DNSQ_INCOMPLETE', 'calls=1'],
              absent=['observed complete', 'installed and started (magitrickled running; configured nfqueue; observed complete'])

        # KAS1811-04A: final checkpoint behavior, directly exercising the
        # helper called by the final self-check. check_* are stubbed exactly
        # like the installer's final checkpoint would call them.
        cfg_legacy = lab / 'config-legacy-082.yaml'
        cfg_legacy.write_text('app:\n  dnsProxy:\n    host:\n      port: 3553\n')
        # The real final checkpoint is called directly under install.sh's set -e.
        final_prelude = 'set -e\n' + base + (
            'check_ok() { echo "[ok] $1"; }\n'
            'check_warn() { echo "[WARN] $1"; }\n'
            'check_info() { echo "[info] $1"; }\n'
            'iptables() { return 0; }\n')
        final_nfq = final_prelude + 'MT_CFG_PATH=%s\n' % cfg_nfq
        final_auto = final_prelude + 'MT_CFG_PATH=%s\n' % cfg_auto
        final_proxy = final_prelude + 'MT_CFG_PATH=%s\n' % cfg_proxy
        final_proxy_remap = final_prelude + 'MT_CFG_PATH=%s\n' % cfg_proxy_remap
        final_legacy = final_prelude + 'MT_PKG_VER=0.8.2-2\nMT_CFG_PATH=%s\n' % cfg_legacy

        # Direct calls, not if/|| contexts that suppress errexit inside a
        # function. Preserve all three probe states and reach the next step.
        for nfq_rc in (0, 1, 2):
            for listener_rc in (0, 1, 2):
                check('final observe under errexit: nfqueue=%d listener=%d' %
                      (nfq_rc, listener_rc),
                      final_auto +
                      'magitrickle_dnsq_observed() { return %d; }\n' % nfq_rc +
                      'magitrickle_dns_listening() { return %d; }\n' % listener_rc +
                      'magitrickle_dns_config\nmagitrickle_dns_observe\n'
                      'printf "RC=%s/%s DONE\\n" "$MT_DNS_NFQ_RC" "$MT_DNS_LISTENER_RC"\n',
                      0, must=['RC=%d/%d DONE' % (nfq_rc, listener_rc)])

        check('final: explicit nfqueue never requires the absent listener',
              final_nfq + 'magitrickle_dnsq_observed() { return 0; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['[ok]', 'nfqueue'],
              absent=['MT_LISTENER_MISSING', 'DNS listener'])
        check('final: auto observes nfqueue without a listener',
              final_auto + 'magitrickle_dnsq_observed() { return 0; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['[ok]', 'observed nfqueue'],
              absent=['MT_LISTENER_MISSING'])
        check('final: auto with neither NFQUEUE nor listener stays UNCONFIRMED, not listener failure',
              final_auto + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_DNS_MODE_UNCONFIRMED'],
              absent=['MT_LISTENER_MISSING'])
        check('final: proxy listener confirmed',
              final_proxy + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 0; }\nmt_final_dns_check\n',
              0, must=['[ok]', 'DNS listener on port 3553 confirmed'])
        check('final: proxy listener missing still warns',
              final_proxy + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_LISTENER_MISSING', 'configured proxy'],
              absent=['[ok]'])
        check('final: MagiTrickle 0.8.x proxy missing listener remains compatible',
              final_legacy + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_LISTENER_MISSING', 'configured proxy'])
        check('final: MagiTrickle 0.8.x proxy listener confirmed',
              final_legacy + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 0; }\nmt_final_dns_check\n',
              0, must=['[ok]', 'DNS listener on port 3553 confirmed'])
        check('final: disableRemap53 missing listener warns without demanding DNAT',
              final_proxy_remap + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_LISTENER_MISSING', 'DNAT is intentionally off'],
              absent=['port-53 DNAT observed'])
        check('final: disableRemap53 listener confirmed',
              final_proxy_remap + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 0; }\nmt_final_dns_check\n',
              0, must=['[ok]', 'DNS listener on port 3553 confirmed', 'disableRemap53=true'])
        check('final: configured nfqueue incomplete is not a listener failure',
              final_nfq + 'magitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_DNSQ_INCOMPLETE'],
              absent=['MT_LISTENER_MISSING'])
        check('final: auto UNKNOWN is reported as UNKNOWN, not listener failure',
              final_auto + 'iptables() { return 1; }\nmagitrickle_dnsq_observed() { return 2; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_DNS_MODE_UNKNOWN'],
              absent=['MT_LISTENER_MISSING'])
        check('final: explicit nfqueue unreadable rules stay informative, not listener failure',
              final_nfq + 'iptables() { return 1; }\nmagitrickle_dnsq_observed() { return 2; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['check unavailable', 'effective mode not confirmed'],
              absent=['MT_LISTENER_MISSING'])
        check('final: proxy with unreadable iptables still reports a missing listener',
              final_proxy + 'iptables() { return 1; }\nmagitrickle_dnsq_observed() { return 2; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['MT_LISTENER_MISSING'],
              absent=['[ok]'])
        check('final: proxy DNAT without a listener is confirmed, not warned',
              final_proxy + 'iptables() { printf \'%s\\n\' \'-A PREROUTING -p udp --dport 53 -j DNAT --to-destination 127.0.0.1:3553\'; }\nmagitrickle_dnsq_observed() { return 1; }\nmagitrickle_dns_listening() { return 1; }\nmt_final_dns_check\n',
              0, must=['[ok]', 'port-53 DNAT observed'],
              absent=['MT_LISTENER_MISSING'])

    print('PASS %d magitrickle runtime gate checks (%s)' % (
        count, ', '.join(' '.join(s) for s in shells_list)), flush=True)


if __name__ == '__main__':
    main()
