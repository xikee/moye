import assert from 'node:assert/strict';
import test from 'node:test';
import { remark } from 'remark';
import inlineLinks from 'remark-inline-links';
import { Clock, Container, Ctx } from '@milkdown/kit/ctx';
import { marksCtx, nodesCtx, remarkPluginsCtx, remarkStringifyOptionsCtx } from '@milkdown/kit/core';
import { schema as commonmarkSchema } from '@milkdown/kit/preset/commonmark';
import { history, undo } from '@milkdown/kit/prose/history';
import { Schema } from '@milkdown/kit/prose/model';
import { EditorState } from '@milkdown/kit/prose/state';
import { ParserState, SerializerState } from '@milkdown/kit/transformer';
import { configureMarkdownFidelity, editorBody, lineEndingOf, referenceFields, remarkSourceFidelity, serializeRichBody, withLineEnding } from '../src/markdown-fidelity.ts';

function parse(source) {
  const processor = remark().use(remarkSourceFidelity).use(inlineLinks);
  return processor.runSync(processor.parse(source), source).children;
}

test('YAML 和连续定义保留原文；链接及图片仍指向第一个同名定义', () => {
  const yaml = '---\r\ntitle: "发布"   # 注释\r\ntags: [qa, markdown]\r\n---   ';
  const defs = '  [UsEd]:  <./手册.md>\r\n   "分行标题"  \r\n[used]: ./duplicate.md\r\n\r\n[reserve]:  ./future.md   ';
  const [metadata, paragraph, image, definitions] = parse([yaml, '[标签][UsEd]', '![图片][used]', defs].join('\r\n\r\n'));
  assert.equal(metadata.value, yaml);
  assert.equal(definitions.value, defs);
  const link = paragraph.children[0];
  assert.equal(link.type, 'link');
  assert.equal(link.url, './手册.md');
  assert.equal(link.title, '分行标题');
  assert.deepEqual(referenceFields(link.reference, link.url, link.title), { identifier: 'used', label: 'UsEd', referenceType: 'full' });
  assert.equal(referenceFields(link.reference, './changed.md', link.title), null);
  assert.equal(image.type, 'image-block');
  assert.equal(image.url, link.url);
  assert.equal(image.reference.label, 'used');
});

test('嵌套定义不重复引用前缀；围栏内的伪定义和正文分隔线不视作元数据', () => {
  const [quote, code, hr, p] = parse('> [q]: /real\n>   "title"\n\n```md\n[fake]: /bad\n---\n```\n\n---\n\n[q]');
  assert.equal(quote.children[0].value, '[q]: /real\n  "title"');
  assert.equal(code.type, 'code');
  assert.equal(hr.type, 'thematicBreak');
  assert.equal(p.children[0].url, '/real');
});

test('真实 Milkdown 文档模型修改末段，再次解析和撤销，文件只改变指定字节', async () => {
  // 只装载应用的 schema 和 remark 配置，不依赖 DOM，也不构建整个应用。
  const ctx = new Ctx(new Container(), new Clock());
  ctx.inject(nodesCtx, []).inject(marksCtx, []).inject(remarkPluginsCtx, []).inject(remarkStringifyOptionsCtx);
  const plugins = commonmarkSchema.map(plugin => plugin(ctx));
  configureMarkdownFidelity({
    use(plugin) { plugins.push(plugin(ctx)); return this; },
    config(fn) { fn(ctx); return this; },
  });
  await Promise.all(plugins.map(start => start()));
  const schema = new Schema({ nodes: Object.fromEntries(ctx.get(nodesCtx)), marks: Object.fromEntries(ctx.get(marksCtx)) });
  const processor = remark();
  ctx.get(remarkPluginsCtx).forEach(({plugin, options}) => processor.use(plugin, options));
  processor.use(inlineLinks);
  const parseDoc = ParserState.create(schema, processor);
  const serialize = SerializerState.create(schema, processor);
  const original = ['---', 'title: 手册', 'tags: [qa, markdown]', '---', '', '[文字][ReF] 和 [ReF][]', '', ' [ReF]: <./手册.md>  ', '  "标题"', '[unused]: ./future.md  ', '', '末段。'].join('\r\n');
  const state = EditorState.create({ schema, doc: parseDoc(original), plugins: [history()] });
  const end = state.doc.content.size - 1;
  const edited = state.apply(state.tr.insertText('改', end));
  const output = serializeRichBody(serialize(edited.doc), original, '\r\n');
  assert.deepEqual(Buffer.from(output), Buffer.from(original + '改'));
  assert.ok(parseDoc(output).eq(edited.doc));
  let reverted;
  assert.ok(undo(edited, tr => { reverted = edited.apply(tr); }));
  assert.equal(serializeRichBody(serialize(reverted.doc), output, '\r\n'), original);
});

test('正文写回与源码写回均使用本文件的换行，保留 BOM 和文件末尾约定', () => {
  for (const eol of ['\r\n', '\n', '\r']) {
    for (const final of ['', eol]) {
      const original = String.fromCharCode(0xfeff) + ['第一段', '', '末段。'].join(eol) + final;
      assert.equal(lineEndingOf(original), eol);
      assert.equal(editorBody(original), original.slice(1));
      assert.equal(serializeRichBody('第一段\n\n末段。甲\n', original, eol), original.replace('末段。', '末段。甲'));
      assert.equal(withLineEnding(withLineEnding(original, '\n'), eol), original);
    }
  }
});
