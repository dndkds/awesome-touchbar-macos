#!/usr/bin/env python3
"""Run the installer against an isolated filesystem and simulated launchd."""
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile

source = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="atb-installer-test-") as directory:
    root = Path(directory)
    bindir, payload, parent, policy, daemons, jobs = [root / n for n in ("bin", "payload", "helpers", "sudoers", "daemons", "jobs")]
    for path in (bindir, payload, parent, policy, daemons, jobs): path.mkdir()
    install_root = parent / "com.arthur.AwesomeTouchBar.PowerMode"
    (install_root / "state").mkdir(parents=True)
    (install_root / "old").mkdir()
    (install_root / "current").symlink_to("old")
    log = root / "events"

    def script(path, contents):
        path.write_text(contents)
        path.chmod(0o755)

    script(install_root / "old" / "apply_mode.sh", f'''#!/bin/bash
printf 'failsafe\\n' >> {shlex.quote(str(log))}
rm -f -- {shlex.quote(str(install_root / 'state' / 'thermal.active'))}
''')
    (install_root / "state" / "thermal.active").write_text("old-session\n")
    for name in ("apply_mode.sh", "com.arthur.AwesomeTouchBar.ThermalController.plist", "com.arthur.AwesomeTouchBar.ThermalWatchdog.plist"):
        shutil.copy(source / name, payload / name)
    script(payload / "mmioshift", "#!/bin/bash\nexit 0\n")
    for name in ("MMIOShift.kext", "VoltageShift.kext"): (payload / name).mkdir()
    script(bindir / "sysctl", "#!/bin/bash\ncase \"$*\" in *hw.model*) echo MacBookPro16,3;; *) echo 'Intel i5-8257U CPU';; esac\n")
    script(bindir / "sw_vers", "#!/bin/bash\necho 13.7.8\n")
    script(bindir / "chown", "#!/bin/bash\nexit 0\n")
    script(bindir / "visudo", "#!/bin/bash\nexit 0\n")
    script(bindir / "install", '''#!/bin/bash
args=()
while (($#)); do
    case "$1" in -o|-g) shift 2;; *) args+=("$1"); shift;; esac
done
exec /usr/bin/install "${args[@]}"
''')
    script(bindir / "launchctl", f'''#!/bin/bash
jobs={shlex.quote(str(jobs))}
log={shlex.quote(str(log))}
case "$1" in
  print) [[ -f "$jobs/${{2#system/}}" ]];;
  bootout) label=${{2#system/}}; printf 'bootout %s\\n' "$label" >> "$log"; rm -f "$jobs/$label";;
  bootstrap) label=${{3##*/}}; label=${{label%.plist}}; printf 'bootstrap %s\\n' "$label" >> "$log"; touch "$jobs/$label";;
  *) exit 1;;
esac
''')
    labels = ["com.arthur.AwesomeTouchBar.ThermalController", "com.arthur.AwesomeTouchBar.ThermalWatchdog"]
    for label in labels: (jobs / label).touch()
    installer = (source / "install_helper.sh").read_text()
    installer = installer.replace('export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C',
                                  f'export PATH={shlex.quote(str(bindir))}:/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C')
    installer = installer.replace('helper_parent=/Library/PrivilegedHelperTools', f'helper_parent={shlex.quote(str(parent))}')
    installer = installer.replace('policy_dir=/private/etc/sudoers.d', f'policy_dir={shlex.quote(str(policy))}')
    installer = installer.replace('daemon_dir=/Library/LaunchDaemons', f'daemon_dir={shlex.quote(str(daemons))}')
    installer = installer.replace('if ((EUID != 0)); then', 'if false; then')
    installer, count = re.subn(r'require_protected_directory\(\) \{.*?\n\}', 'require_protected_directory() { return 0; }', installer, count=1, flags=re.S)
    assert count == 1
    script(payload / "install_helper.sh", installer)
    env = dict(os.environ, SUDO_USER="tester")

    def run(*args, expected=0):
        result = subprocess.run([str(payload / "install_helper.sh"), *args], env=env, text=True, capture_output=True)
        assert result.returncode == expected, (result.stdout, result.stderr, result.returncode)

    # A missing staged binary must not interrupt the old live services.
    run("install", str(payload), expected=71)
    assert not log.exists() and (install_root / "current").readlink() == Path("old")
    script(payload / "thermal-controller", "#!/bin/bash\nexit 0\n")
    run("install", str(payload))
    events = log.read_text().splitlines()
    assert events[0] == "failsafe" and events[1].startswith("bootout ")
    assert all((jobs / label).exists() and (daemons / (label + ".plist")).exists() for label in labels)
    assert (install_root / "current" / "thermal-controller").exists()
    assert (policy / "awesometouchbar-powermode").exists()
    run("revoke")
    assert not any((jobs / label).exists() or (daemons / (label + ".plist")).exists() for label in labels)
    assert not (policy / "awesometouchbar-powermode").exists()
    print("installer isolation scenarios passed")
