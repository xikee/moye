import type { Editor } from '@milkdown/kit/core';
import { remarkPluginsCtx } from '@milkdown/kit/core';
import { imageSchema, linkSchema } from '@milkdown/kit/preset/commonmark';
import { $node } from '@milkdown/kit/utils';
import type { MarkdownNode } from '@milkdown/kit/transformer';
import type { Definition, Literal, Root } from 'mdast';
import type { Extension } from 'mdast-util-from-markdown';
import { definitions } from 'mdast-util-definitions';
import remarkFrontmatter from 'remark-frontmatter';
import type { Plugin } from 'unified';

type Reference = { identifier: string; label: string; referenceType: string; url: string; title: string | null };

declare module 'mdast' {
  interface RootContentMap {
    moyeSourceBlock: Literal & { type: 'moyeSourceBlock' };
  }
}

// 保存嵌套定义的原始 token，不包含列表或引用容器负责输出的外层标记。
const definitionSource: Extension = { exit: { definition(token) {
  const node = this.stack[this.stack.length - 1] as Definition;
  node.data = { ...node.data, raw: this.sliceSerialize(token) };
  this.exit(token);
} } };

export const remarkSourceFidelity: Plugin<[], Root> = function () {
  remarkFrontmatter.call(this, ['yaml']);
  const data = this.data();
  (data.fromMarkdownExtensions ??= []).push(definitionSource);
  (data.toMarkdownExtensions ??= []).push({ handlers: { moyeSourceBlock: node => node.value } });
  return (tree, file) => {
    const lookup = definitions(tree);
    const source = String(file);
    function walk(parent: MarkdownNode) {
      const children = parent.children ?? [];
      for (let i = 0; i < children.length; i++) {
        const node = children[i];
        if (node.type === 'definition' || node.type === 'yaml') {
          const kind = node.type;
          let raw = (node.data as { raw?: string } | undefined)?.raw;
          if (parent.type === 'root') {
            const start = node.position!.start;
            let end = node.position!.end;
            // Keep indentation and the original separators between adjacent definitions.
            let next = i + 1;
            while (kind === 'definition' && children[next]?.type === 'definition') {
              end = children[next++].position!.end;
            }
            children.splice(i + 1, next - i - 1);
            raw = source.slice(start.offset! - start.column + 1, end.offset);
          }
          children[i] = { type: 'moyeSourceBlock', value: raw };
        } else if (node.type === 'linkReference' || node.type === 'imageReference') {
          const def = lookup(String(node.identifier));
          if (!def) continue;
          node.reference = { identifier: node.identifier, label: node.label, referenceType: node.referenceType, url: def.url, title: def.title ?? null };
          node.type = node.type === 'linkReference' ? 'link' : 'moyeImageReference';
          node.url = def.url;
          node.title = def.title;
          walk(node);
        } else if (node.children) {
          walk(node);
          const image = node.children[0];
          if (node.type === 'paragraph' && node.children.length === 1 && image.type === 'moyeImageReference') {
            children[i] = { ...image, type: 'image-block' };
          }
        }
      }
    }
    walk(tree as unknown as MarkdownNode);
  };
};

const sourceBlock = $node('moye_source_block', () => ({
  group: 'block', atom: true, selectable: false,
  attrs: { raw: { validate: 'string' } },
  toDOM: () => ['div', { hidden: 'hidden', 'aria-hidden': 'true' }],
  parseMarkdown: {
    match: node => node.type === 'moyeSourceBlock',
    runner: (state, node, type) => { state.addNode(type, { raw: node.value }); },
  },
  toMarkdown: {
    match: node => node.type.name === 'moye_source_block',
    runner: (state, node) => { state.addNode('moyeSourceBlock', undefined, node.attrs.raw); },
  },
}));

// A user changing the destination in the link/image popover gets an inline destination.
export function referenceFields(reference: Reference | null, url: string, title: string | null) {
  if (!reference || reference.url !== url || (reference.title ?? '') !== (title ?? '')) return null;
  const { identifier, label, referenceType } = reference;
  return { identifier, label, referenceType };
}

export function configureMarkdownFidelity(editor: Editor) {
  editor.use(sourceBlock).config(ctx => {
    // Run before CommonMark's remark-inline-links removes the definitions.
    ctx.update(remarkPluginsCtx, plugins => [
      { plugin: remarkSourceFidelity, options: {} }, ...plugins,
    ]);
    ctx.update(linkSchema.key, previous => ctx => {
      const schema = previous(ctx);
      return {
        ...schema, attrs: { ...schema.attrs, reference: { default: null } },
        toDOM: (mark, inline) => schema.toDOM!(mark.type.create({ href: mark.attrs.href, title: mark.attrs.title }), inline),
        parseMarkdown: { ...schema.parseMarkdown, runner: (state, node, type) => {
          state.openMark(type, { href: node.url, title: node.title, reference: node.reference ?? null });
          state.next(node.children).closeMark(type);
        } },
        toMarkdown: { ...schema.toMarkdown, runner: (state, mark, node) => {
          const ref = referenceFields(mark.attrs.reference, mark.attrs.href, mark.attrs.title);
          if (ref) state.withMark(mark, 'linkReference', undefined, ref);
          else return schema.toMarkdown.runner(state, mark, node);
        } },
      };
    });
    ctx.update(imageSchema.key, previous => ctx => {
      const schema = previous(ctx);
      return {
        ...schema, attrs: { ...schema.attrs, reference: { default: null } },
        toDOM: (node) => schema.toDOM!(node.type.create({ ...node.attrs, reference: null })),
        parseMarkdown: {
          match: node => node.type === 'moyeImageReference' || schema.parseMarkdown.match(node),
          runner: (state, node, type) => {
            state.addNode(type, { src: node.url, alt: node.alt ?? '', title: node.title ?? '', reference: node.reference ?? null });
          },
        },
        toMarkdown: { ...schema.toMarkdown, runner: (state, node) => {
          const ref = referenceFields(node.attrs.reference, node.attrs.src, node.attrs.title);
          if (ref) state.addNode('imageReference', undefined, undefined, { ...ref, alt: node.attrs.alt });
          else schema.toMarkdown.runner(state, node);
        } },
      };
    });
  });
}

const bom = String.fromCharCode(0xfeff);

export function editorBody(source: string) {
  return source.startsWith(bom) ? source.slice(1) : source;
}

export function serializeRichBody(serialized: string, previous: string, ending: string) {
  const body = /[\r\n]$/.test(previous) ? serialized : serialized.replace(/\n$/, '');
  return (previous.startsWith(bom) ? bom : '') + withLineEnding(body, ending);
}

export function lineEndingOf(source: string) {
  return source.match(/\r\n|\r|\n/)?.[0] ?? '\n';
}

export function withLineEnding(source: string, ending: string) {
  return source.replace(/\r\n|\r|\n/g, ending);
}
