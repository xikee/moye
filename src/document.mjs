// 与 Milkdown 的标题 ID 规则一致，重复名称及显式的 -1 后缀也各有目标。
export function headingIds() {
  const used = new Set();
  const next = new Map();
  return text => {
    const base = text.trim().toLowerCase().replace(/\s+/g, '-') || 'section';
    let suffix = next.get(base) ?? 0;
    let id = base;
    while (used.has(id)) id = `${base}-${++suffix}`;
    next.set(base, suffix);
    used.add(id);
    return id;
  };
}

function headingText(node) {
  if (node.type === 'break') return ' ';
  return node.value ?? node.alt ?? node.children?.map(headingText).join('') ?? '';
}

/** @param {import('unist').Node} tree */
export function documentOutline(tree) {
  const idFor = headingIds();
  /** @type {{ id: string, text: string, level: number, line: number }[]} */
  const result = [];
  function visit(node) {
    if (node.type === 'heading') {
      const text = headingText(node).trim().replace(/\s+/g, ' ');
      result.push({ id: idFor(text), text, level: node.depth, line: node.position.start.line });
    } else if (node.children) {
      for (const child of node.children) visit(child);
    }
  }
  visit(tree);
  return result;
}

export function documentStats(markdown) {
  const text = markdown.replace(/```[\s\S]*?```|~~~[\s\S]*?~~~/g, '').replace(/!\[[^\]]*\]\([^)]*\)/g, '').replace(/\[([^\]]+)\]\([^)]*\)/g, '$1').replace(/[#*_`>~|\[\]]/g, '');
  const chinese = text.match(/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]/gu)?.length ?? 0;
  const words = text.replace(/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]/gu, ' ').match(/[\p{L}\p{N}]+/gu)?.length ?? 0;
  const count = chinese + words;
  return { count, lines: markdown.split('\n').length, minutes: Math.max(1, Math.ceil(count / 350)) };
}

export function safeFilename(name) {
  return name.replace(/[\x00-\x1f/\\:]/g, '-').trim() || '未命名';
}
