"""逐段對照 main 的預設查詢、計時、解析及底列，包含已合入的結果旁聽。"""
import subprocess
from pathlib import Path

path = 'Sources/Workbench/Usage.swift'
base = subprocess.check_output(['git', 'show', 'main:' + path], text=True)
current = Path(path).read_text()
assert 'ClaudeAccountUsage.withSlot' not in current
glance = current.split('static func glance(for accountID:', 1)[1].split('\n    }', 1)[0]
assert 'snapshot.error' not in glance and 'staleText: snapshot.isStale' in glance
assert 'guard let accountID else { return shared.glance }' in current
for signature in ['private func restartTimer()', 'func refresh(includeExtraKeys:', 'static func parse(_ text:',
                  'func claudeFreshness(', 'var glance:', 'func glanceGroups(', 'private static func runDetailed(', 'private static func environment()', 'static func runProcessDetailed(']:
    def body(src):
        return src.split('    ' + signature, 1)[1].split('\n    }', 1)[0]
    assert body(base) == body(current), signature
print('PASS default main timer, refresh, command, parser, freshness, glance')
