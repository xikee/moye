import test from 'node:test';
import assert from 'node:assert/strict';
import { unified } from 'unified';
import remarkParse from 'remark-parse';
import { documentOutline, documentStats, safeFilename } from '../src/document.mjs';

const outline = markdown => documentOutline(unified().use(remarkParse).parse(markdown));

test('大纲忽略围栏内标题，支持 ATX 与 Setext 标题', () => {
  const markdown = '# 标题\n\n```md\n# 代码中的标题\n```\n\n## **子标题** ##\n\nSetext\n------\n\n~~~\n### 也是代码\n~~~';
  assert.deepEqual(outline(markdown).map(({ level, text }) => ({ level, text })), [
    { level: 1, text: '标题' }, { level: 2, text: '子标题' }, { level: 2, text: 'Setext' },
  ]);
});

test('大纲保留引用、列表、重复标题和字面标点，并定位到真实源码行', () => {
  const md = ['# 文档', '', '> ## **安装**', '> ```', '> # 非标题', '> ```', '',
    '- ### `C#`', '', '## file_name ##', '', '安装-1', '------', '', '## [安装](./docs)', '', '## 安装'].join('\r\n');
  assert.deepEqual(outline(md), [
    { id: '文档', text: '文档', level: 1, line: 1 },
    { id: '安装', text: '安装', level: 2, line: 3 },
    { id: 'c#', text: 'C#', level: 3, line: 8 },
    { id: 'file_name', text: 'file_name', level: 2, line: 10 },
    { id: '安装-1', text: '安装-1', level: 2, line: 12 },
    { id: '安装-2', text: '安装', level: 2, line: 15 },
    { id: '安装-3', text: '安装', level: 2, line: 17 },
  ]);
});

test('中文字符和西文单词分别计数，排除链接地址、图片和代码', () => {
  const markdown = '# 你好 world\n\n[链接](https://example.com) ![图片](image.png)\n\n```js\nconst hidden = 42;\n```';
  assert.equal(documentStats(markdown).count, 5);
  assert.equal(documentStats(markdown).lines, 7);
  assert.equal(documentStats(markdown).minutes, 1);
});

test('空文档的状态与保存文件名边界', () => {
  assert.deepEqual(documentStats(''), { count: 0, lines: 1, minutes: 1 });
  assert.equal(safeFilename('../a:b\\c'), '..-a-b-c');
  assert.equal(safeFilename('  '), '未命名');
});
