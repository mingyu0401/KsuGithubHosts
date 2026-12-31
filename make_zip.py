import os, re, zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, 'module')
OUT_DIR = os.path.expanduser('~/Downloads')
os.makedirs(OUT_DIR, exist_ok=True)

# 包名带上版本号：KsuGithubHosts-v3.0.9.zip
# 版本从 module.prop 读取，避免手写和实际版本脱节。
def read_version(src):
    with open(os.path.join(src, 'module.prop'), encoding='utf-8') as fh:
        for line in fh:
            m = re.match(r'\s*version\s*=\s*(\S+)', line)
            if m:
                return m.group(1)
    raise SystemExit('module.prop 里没找到 version=')

VERSION = read_version(SRC)
DST = os.path.join(OUT_DIR, 'KsuGithubHosts-%s.zip' % VERSION)

EXEC_EXT = ('.sh',)
EXEC_NAMES = {'bin/access_relay'}

# 运行时产物不打包
SKIP_DIRS = {'logs', 'state'}
SKIP_FILES = {
    'hosts/merged_hosts', 'hosts/merged_hosts.tmp',
    'hosts/system_hosts.bak', 'hosts/relay_pinned_ips.txt',
    'hosts/relay_candidates.txt',
}

entries = [(os.path.join(ROOT, 'LICENSE'), 'LICENSE')]
for root, dirs, files in os.walk(SRC):
    dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
    for f in sorted(files):
        full = os.path.join(root, f)
        rel = os.path.relpath(full, SRC).replace(os.sep, '/')
        if rel in SKIP_FILES:
            continue
        entries.append((full, rel))

if os.path.exists(DST):
    os.remove(DST)

with zipfile.ZipFile(DST, 'w', zipfile.ZIP_DEFLATED) as z:
    for full, rel in entries:
        info = zipfile.ZipInfo(rel, date_time=(2026, 12, 12, 1, 54, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        executable = rel in EXEC_NAMES or rel.endswith(EXEC_EXT)
        mode = 0o755 if executable else 0o644
        # Unix 权限位放在 external_attr 高 16 位，并标记为 Unix 来源
        info.external_attr = (mode & 0xFFFF) << 16 | (0o100000 << 16)
        info.create_system = 3
        with open(full, 'rb') as fh:
            z.writestr(info, fh.read())

print('打包完成：%d 个文件' % len(entries))
print('版本：%s' % VERSION)
print('输出：%s' % DST)
print('大小：%.2f MB' % (os.path.getsize(DST) / 1048576))
