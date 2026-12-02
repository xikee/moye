import type { Editor } from '@milkdown/kit/core';
import { editorViewCtx, parserCtx } from '@milkdown/kit/core';
import { imageBlockSchema } from '@milkdown/kit/component/image-block';
import { DOMSerializer } from '@milkdown/kit/prose/model';
import katex from 'katex';
import { configureMarkdownFidelity, referenceFields } from './markdown-fidelity';

// Crepe 默认把 Markdown alt 用作缩放比例；文档语义与显示尺寸应独立保存。
export function configureMarkdown(editor: Editor) {
  configureMarkdownFidelity(editor);
  editor.config(ctx => {
    ctx.update(imageBlockSchema.key, previous => ctx => {
      const schema = previous(ctx);
      return {
        ...schema,
        attrs: { ...schema.attrs, alt: { default: '', validate: 'string' }, reference: { default: null } },
        parseDOM: [{
          tag: 'img[data-type="image-block"]',
          getAttrs: dom => {
            const image = dom as HTMLElement;
            const ratio = Number(image.getAttribute('ratio') ?? 1);
            return {
              src: image.getAttribute('src') || '',
              alt: image.getAttribute('alt') || '',
              caption: image.getAttribute('title') || image.getAttribute('caption') || '',
              ratio: Number.isFinite(ratio) && ratio > 0 ? ratio : 1,
            };
          },
        }],
        toDOM: node => ['img', {
          'data-type': 'image-block', src: node.attrs.src, alt: node.attrs.alt,
          title: node.attrs.caption, ratio: node.attrs.ratio,
        }],
        parseMarkdown: {
          match: node => node.type === 'image-block',
          runner: (state, node, type) => {
            state.addNode(type, {
              src: node.url as string, alt: (node.alt as string | null) ?? '',
              caption: (node.title as string | null) ?? '', ratio: 1, reference: node.reference ?? null,
            });
          },
        },
        toMarkdown: {
          match: node => node.type.name === 'image-block',
          runner: (state, node) => {
            state.openNode('paragraph');
            const ref = referenceFields(node.attrs.reference, node.attrs.src, node.attrs.caption);
            if (ref) state.addNode('imageReference', undefined, undefined, { ...ref, alt: node.attrs.alt });
            else state.addNode('image', undefined, undefined, {
              url: node.attrs.src, alt: node.attrs.alt, title: node.attrs.caption || null,
            });
            state.closeNode();
          },
        },
      };
    });
  });
}

// WebKit 和离线浏览器直接排版 MathML，无需编辑器样式、脚本或字体文件。
function exportMath(source: string, displayMode: boolean): HTMLElement {
  const wrapper = document.createElement(displayMode ? 'div' : 'span');
  katex.render(source, wrapper, { displayMode, output: 'mathml', throwOnError: false, trust: false });
  return wrapper;
}

// 导出解析独立文档，不替换编辑器状态，避免影响光标、撤销和正文历史。
export function documentHTML(editor: Editor, markdown?: string): string {
  return editor.action(ctx => {
    const doc = markdown === undefined ? ctx.get(editorViewCtx).state.doc : ctx.get(parserCtx)(markdown);
    if (!doc) throw new Error('无法解析 Markdown');
    const schema = DOMSerializer.fromSchema(doc.type.schema);
    const serializer = new DOMSerializer({
      ...schema.nodes,
      math_inline: node => exportMath(node.attrs.value, false),
      code_block: node => String(node.attrs.language).toLowerCase() === 'latex'
        ? exportMath(node.textContent, true) : schema.nodes.code_block(node),
    }, schema.marks);
    const template = document.createElement('template');
    template.content.append(serializer.serializeFragment(doc.content, { document: template.content.ownerDocument }));
    return template.innerHTML;
  });
}
