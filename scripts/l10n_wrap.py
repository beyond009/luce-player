#!/usr/bin/env python3
"""把 Swift 源码里的中文界面字符串包成 String(localized: "…")。

用法: l10n_wrap.py [--dry] 文件...
规则:
- 只包含有中文的字符串字面量 (插值里的内容不算; 插值里嵌套的字符串单独判断)
- 跳过: 注释、原始字符串 #"…"# (正则)、已经是 String(localized:) 的、
  SwiftUI 自动本地化的位置 (Text("…")、Button("…") 等直接参数)、
  print/log/fatalError/assert/NSLog 里的 (开发日志)、
  case 模式和 ==/!= 比较 (那是在匹配数据, 不是显示)
"""
import re, sys

CJK = re.compile(r'[㐀-鿿＀-￯　-〿]')
SWIFTUI = re.compile(r'(?:\b(?:Text|Button|Label|Toggle|TextField|SecureField|Section|Picker|Menu|LabeledContent|'
                     r'GroupBox|DisclosureGroup|ContentUnavailableView|Link)\(\s*|'
                     r'\.(?:help|navigationTitle|alert|confirmationDialog|searchable\(text:[^,]*,\s*prompt:)\(\s*)$')
LOGCALL = re.compile(r'\b(?:print|log|fatalError|assert|assertionFailure|precondition|preconditionFailure|NSLog|debugPrint|dlog)\(')
COMPARE = re.compile(r'(?:==|!=|~=)\s*$|^\s*case\s+(?:let\s+)?$|^\s*case\s.*,\s*$')


def parse_literals(src):
    """返回所有字符串字面量: (start, end, own_text, multiline)。包含插值里嵌套的。"""
    out = []
    i, n = 0, len(src)

    def skip_code(i, stop_paren):
        depth = 0
        while i < n:
            c = src[i]
            if src.startswith('//', i):
                j = src.find('\n', i); i = n if j < 0 else j; continue
            if src.startswith('/*', i):
                j = src.find('*/', i + 2); i = n if j < 0 else j + 2; continue
            if c == '#' and re.match(r'#+"', src[i:]):
                m = re.match(r'(#+)("""|")', src[i:])
                hashes, q = m.group(1), m.group(2)
                end = src.find(q + hashes, i + len(m.group(0)))
                i = n if end < 0 else end + len(q) + len(hashes); continue
            if c == '"':
                i = read_literal(i); continue
            if stop_paren:
                if c == '(': depth += 1
                elif c == ')':
                    if depth == 0: return i + 1
                    depth -= 1
            i += 1
        return i

    def read_literal(i):
        multi = src.startswith('"""', i)
        q = '"""' if multi else '"'
        start = i
        i += len(q)
        own = []
        while i < n:
            if src.startswith('\\(', i):
                i = skip_code(i + 2, True); own.append('\x00'); continue
            if src[i] == '\\':
                own.append(src[i:i + 2]); i += 2; continue
            if src.startswith(q, i):
                i += len(q)
                out.append((start, i, ''.join(own), multi))
                return i
            if not multi and src[i] == '\n':
                return i  # 不完整, 放弃
            own.append(src[i]); i += 1
        return i

    skip_code(0, False)
    return out


def should_wrap(src, s, e, own):
    if not CJK.search(own):
        return False
    line_start = src.rfind('\n', 0, s) + 1
    prefix = src[line_start:s]
    stripped = prefix.lstrip()
    if stripped.startswith('//'):
        return False
    if re.search(r'localized:\s*$', prefix) or re.search(r'NSLocalizedString\(\s*$', prefix):
        return False
    if SWIFTUI.search(prefix):
        return False
    if re.search(r'(?:charactersIn|separator|separatedBy|of|with|prefix|suffix|hasPrefix|hasSuffix|contains|forKey|named)\s*:?\s*\(?\s*$', prefix):
        return False   # 字符集 / 字符串处理 / 键名: 是数据不是显示
    if COMPARE.search(prefix):
        return False
    # 后面紧跟 == / : (case 模式) 也算比较
    after = src[e:e + 6]
    if re.match(r'\s*(==|!=)', after):
        return False
    if re.match(r'^\s*case\b', prefix) and re.match(r'\s*[:,]', after):
        return False
    # 在日志调用里 (同一行内, 括号还没闭合)
    for m in LOGCALL.finditer(prefix):
        seg = prefix[m.end():]
        if seg.count('(') - seg.count(')') >= 0:
            return False
    return True


def wrap_file(path, dry):
    src = open(path, encoding='utf-8').read()
    lits = parse_literals(src)
    targets = [(s, e) for (s, e, own, multi) in lits if should_wrap(src, s, e, own)]
    # 从后往前替换; 嵌套的字面量 (在外层插值里) 先替换内层再替换外层, 位置要从后往前
    edits = sorted(targets, key=lambda t: (t[0], -t[1]), reverse=True)
    new = src
    # 用插入法: 在 end 处插 ")", 在 start 处插 "String(localized: "; 按位置从大到小插入保证位置有效
    inserts = []
    for s, e in targets:
        inserts.append((e, ')'))
        inserts.append((s, 'String(localized: '))
    for pos, text in sorted(inserts, key=lambda t: t[0], reverse=True):
        new = new[:pos] + text + new[pos:]
    if not dry and new != src:
        open(path, 'w', encoding='utf-8').write(new)
    return len(targets), [src[s:e].replace('\n', '⏎')[:90] for s, e in targets]


if __name__ == '__main__':
    args = sys.argv[1:]
    dry = '--dry' in args
    show = '--show' in args
    files = [a for a in args if not a.startswith('--')]
    total = 0
    for f in files:
        k, items = wrap_file(f, dry)
        total += k
        print(f'{k:4d}  {f}')
        if show:
            for it in items: print('        ', it)
    print(f'total {total}' + (' (dry run)' if dry else ''))
