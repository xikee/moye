import { Crepe } from '@milkdown/crepe';
import { editorViewCtx, remarkCtx } from '@milkdown/kit/core';
import { $prose, callCommand, replaceAll } from '@milkdown/kit/utils';
import { toggleStrongCommand, toggleEmphasisCommand } from '@milkdown/kit/preset/commonmark';
import { toggleLinkCommand } from '@milkdown/kit/component/link-tooltip';
import { Plugin, PluginKey, TextSelection } from '@milkdown/kit/prose/state';
import { undoDepth as richUndoDepth } from '@milkdown/kit/prose/history';
import { Decoration, DecorationSet } from '@milkdown/kit/prose/view';
import { EditorState } from '@codemirror/state';
import { EditorView, lineNumbers, keymap, highlightActiveLine } from '@codemirror/view';
import { defaultKeymap, history, historyKeymap, indentWithTab, undoDepth as sourceUndoDepth } from '@codemirror/commands';
import { markdown } from '@codemirror/lang-markdown';
import { defaultHighlightStyle, syntaxHighlighting } from '@codemirror/language';
import { SearchQuery, setSearchQuery, getSearchQuery, search } from '@codemirror/search';
import { createIcons, PanelLeft, FileText, CodeXml, Scan, SunMoon, Save, Ellipsis, SquarePen, FolderOpen, FolderPlus, CircleHelp, Search, ChevronUp, ChevronDown, X, FilePlus2, Files, FileCode2, FileDown, TextCursorInput, Keyboard } from 'lucide';
import '@milkdown/crepe/theme/common/style.css';
import '@milkdown/crepe/theme/classic.css';
import './style.css';
import { documentOutline, documentStats, headingIds, safeFilename } from './document.mjs';
import { welcome } from './welcome';
import { editorBody, lineEndingOf, serializeRichBody, withLineEnding } from './markdown-fidelity';
import { installReadingGestures, shouldFollowDocumentLink, sourceAccess, sourceAccessRules } from './reading-mode';
import { configureMarkdown, documentHTML } from './markdown-editor';

type FileEntry = { name: string; path: string; relative?: string };
type DocumentPayload = { content: string; name: string; path?: string; dirty?: boolean; recovered?: boolean; generation?: number };
type NativePayload = { action: string; [key: string]: unknown };
declare global {
  interface Window {
    __moyeWelcome: string;
    webkit?: { messageHandlers: { native: { postMessage: (payload: NativePayload) => void } } };
    moye: {
      load: (payload: DocumentPayload) => void;
      reload: (content: string, baseline: string, generation: number) => boolean;
      state: (payload: { name: string; dirty: boolean; path?: string; status?: string }) => void;
      files: (files: FileEntry[], folder?: string) => void;
      sidebar: (panel: 'outline' | 'files', hidden: boolean) => void;
      command: (command: string) => void;
      toast: (message: string) => void;
      exportHTML: () => string;
      preparePrint: () => void;
      debugState: () => object;
    };
  }
}

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;
const native = (action: string, data: Record<string, unknown> = {}) => {
  if (window.webkit) window.webkit.messageHandlers.native.postMessage({ action, ...data });
  else browserAction(action, data);
};
const savedTheme = localStorage.getItem('moye-theme');
document.documentElement.dataset.theme = savedTheme === 'dark' || savedTheme === 'light'
  ? savedTheme
  : matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';

let currentMarkdown = welcome;
let richMarkdown = welcome;
let documentLineEnding = lineEndingOf(welcome);
let currentName = '开始书写.md';
let currentPath = '';
let sourceMode = false;
let readingMode = false;
let suppressChanges = true;
let documentGeneration = 0;
let source: EditorView;
let outlineTimer: ReturnType<typeof setTimeout>;
let toastTimer: ReturnType<typeof setTimeout>;
let searchTerm = '';
let matches: { from: number; to: number }[] = [];
let activeSearchRange: { from: number; to: number } | undefined;
let zoom = Number(localStorage.getItem('moye-zoom') || 100);
let fileEntries: FileEntry[] = [];
const filePageSize = 500;
let fileLimit = filePageSize;
type Heading = ReturnType<typeof documentOutline>[number];
type ReadingPosition = { previous?: string; next?: string; fraction: number };
let headings: Heading[] = [];
let richHeadings: Heading[] = [];
let headingById = new Map<string, Heading>();
let outlineMarkdown: string | undefined;
const richTargets = new Map<string, HTMLElement>();
let selectedHeading: string | undefined;
let pendingPosition: ReadingPosition | undefined;
const readingHistory: ReadingPosition[] = [];

createIcons({ icons: { PanelLeft, FileText, CodeXml, Scan, SunMoon, Save, Ellipsis, SquarePen, FolderOpen, FolderPlus, CircleHelp, Search, ChevronUp, ChevronDown, X, FilePlus2, Files, FileCode2, FileDown, TextCursorInput, Keyboard }, attrs: { 'stroke-width': 1.65 } });

const searchPlugin = $prose(() => new Plugin({
  key: new PluginKey('moyeSearch'),
  state: {
    init: () => DecorationSet.empty,
    apply(tr, old) {
      if (!tr.docChanged && !tr.getMeta('moyeSearch')) return old;
      if (sourceMode) return DecorationSet.empty;
      matches = [];
      if (!searchTerm) return DecorationSet.empty;
      if (activeSearchRange && tr.docChanged) {
        activeSearchRange = { from: tr.mapping.map(activeSearchRange.from, 1), to: tr.mapping.map(activeSearchRange.to, -1) };
      }
      const pattern = new RegExp(searchTerm.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'giu');
      tr.doc.descendants((node, pos) => {
        if (!node.isTextblock) return;
        const text = node.textBetween(0, node.content.size, '', '\ufffc');
        for (const match of text.matchAll(pattern)) {
          const from = pos + 1 + match.index!;
          matches.push({ from, to: from + match[0].length });
        }
      });
      return DecorationSet.create(tr.doc, matches.map(match => Decoration.inline(match.from, match.to, { class: 'search-match' })));
    },
  },
  props: { decorations(state) { return this.getState(state); } },
  view: () => ({ update: () => { if (!sourceMode && searchTerm) renderSearchCount(); } }),
}));

$('rich-editor').addEventListener('click', event => {
  if (sourceMode || event.button !== 0) return;
  const anchor = event.target instanceof Element ? event.target.closest('.ProseMirror a[href]') : null;
  const href = anchor?.getAttribute('href');
  if (!href?.startsWith('#')) return;
  event.preventDefault();
  if (!shouldFollowDocumentLink(event, readingMode)) return;
  event.stopPropagation();
  let id = href.slice(1);
  try { id = decodeURIComponent(id); } catch { /* 字面百分号也是合法的标题文字。 */ }
  if (outlineMarkdown !== currentMarkdown) refreshDocument();
  const target = headingById.get(id.toLowerCase());
  if (target) jumpToHeading(target);
  else toast('找不到这个标题');
}, true);

installReadingGestures($('editor-scroll'), () => readingMode);
$('rich-editor').addEventListener('click', event => {
  if (sourceMode || event.button !== 0) return;
  const anchor = event.target instanceof Element ? event.target.closest<HTMLAnchorElement>('.ProseMirror a[href]') : null;
  const href = anchor?.getAttribute('href')?.trim();
  if (!anchor || !href || href.startsWith('#')) return;
  const external = /^(?:https?:|mailto:)/i.test(href);
  if (!readingMode && external) return;
  const follow = shouldFollowDocumentLink(event, readingMode);
  if (follow && external && window.webkit && event.isTrusted) {
    event.stopPropagation(); // 保留默认链接激活，由原生导航代理交给系统浏览器。
    return;
  }
  event.preventDefault();
  if (!follow) return;
  event.stopPropagation();
  if (!event.isTrusted) return;
  if (external) {
    window.open(anchor.href, '_blank', 'noopener,noreferrer');
  } else if (!/^(?:[a-z][a-z\d+.-]*:|\/\/)/i.test(href)) {
    // 使用原始字符串，让原生端以文档目录而非 moye://app/ 为基准解析。
    if (window.webkit) native('openLocalLink', { href, generation: documentGeneration });
    else toast('浏览器不能访问相邻文件，请在桌面应用中打开本地链接');
  }
}, true);

async function imageData(file: File): Promise<string> {
  if (file.size > 10 * 1024 * 1024) { toast('图片请控制在 10 MB 以内'); throw new Error('图片过大'); }
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(file);
  });
}

const crepe = new Crepe({
  root: $('rich-editor'),
  defaultValue: welcome,
  features: { [Crepe.Feature.TopBar]: false, [Crepe.Feature.AI]: false },
  featureConfigs: {
    [Crepe.Feature.Placeholder]: { text: '写下第一个字，让想法慢慢展开…', mode: 'doc' },
    [Crepe.Feature.ImageBlock]: {
      onUpload: imageData, inlineOnUpload: imageData, blockOnUpload: imageData,
      inlineUploadButton: '选择图片', blockUploadButton: '选择图片',
      inlineUploadPlaceholderText: '粘贴图片地址', blockUploadPlaceholderText: '粘贴图片地址，或选择本地图片',
      blockCaptionPlaceholderText: '添加图片说明', inlineConfirmButton: '插入', blockConfirmButton: '插入',
      proxyDomURL: (url) => {
        if (!url || /^(?:https?:|data:|blob:|moye:)/i.test(url)) return url;
        if (window.webkit) return `moye://document/${url.replace(/^\.\//, '')}`;
        return url;
      },
    },
    [Crepe.Feature.BlockEdit]: {
      textGroup: { label: '基础段落', text: { label: '正文' }, h1: { label: '一级标题' }, h2: { label: '二级标题' }, h3: { label: '三级标题' }, h4: { label: '四级标题' }, h5: { label: '五级标题' }, h6: { label: '六级标题' }, quote: { label: '引用' }, divider: { label: '分割线' } },
      listGroup: { label: '列表', bulletList: { label: '无序列表' }, orderedList: { label: '有序列表' }, taskList: { label: '任务清单' } },
      advancedGroup: { label: '更多内容', image: { label: '图片' }, codeBlock: { label: '代码块' }, table: { label: '表格' }, math: { label: '数学公式' } },
    },
  },
});
configureMarkdown(crepe.editor);
crepe.editor.use(searchPlugin);
crepe.editor.use($prose(() => new Plugin({
  // Contenteditable 本身不拦截任务项、浮动工具栏和撤销命令直接派发的事务。
  filterTransaction: tr => !readingMode || suppressChanges || (!tr.docChanged && !tr.storedMarksSet),
  props: { attributes: () => ({ tabindex: '0', 'aria-readonly': String(readingMode) }) },
})));
// 直接观察 ProseMirror 文档变更，避免 Milkdown 的 200ms 防抖漏掉紧接着的保存。
crepe.editor.use($prose(() => new Plugin({
  view: () => ({
    update(view, previous) {
      if (!suppressChanges && !sourceMode && !previous.doc.eq(view.state.doc)) {
        richMarkdown = serializeRichBody(crepe.getMarkdown(), currentMarkdown, documentLineEnding);
        changed(richMarkdown);
      }
    },
  }),
})));

function changed(markdown: string) {
  if (currentMarkdown === markdown) return;
  currentMarkdown = markdown;
  native('change', { content: markdown, generation: documentGeneration });
  if (!window.webkit) {
    localStorage.setItem('moye-browser-draft', markdown);
    setDocumentState({ name: currentName, dirty: true, status: '草稿已暂存' });
  }
  clearTimeout(outlineTimer);
  outlineTimer = setTimeout(refreshDocument, 160);
}

function refreshDocument() {
  const stats = documentStats(currentMarkdown);
  $('word-count').textContent = `${stats.count.toLocaleString()} 字`;
  $('line-count').textContent = `${stats.lines} 行`;
  $('reading-time').textContent = `${stats.minutes} 分钟阅读`;
  if (outlineMarkdown !== currentMarkdown) {
    headings = crepe.editor.action(ctx => {
      const remark = ctx.get(remarkCtx), body = editorBody(currentMarkdown);
      return documentOutline(remark.runSync(remark.parse(body), body));
    });
    headingById = new Map(headings.map(heading => [heading.id, heading]));
    outlineMarkdown = currentMarkdown;
  }
  if (!sourceMode) {
    richTargets.clear();
    crepe.editor.action(ctx => {
      const view = ctx.get(editorViewCtx);
      const idFor = headingIds();
      view.state.doc.descendants((node, pos) => {
        if (node.type.name !== 'heading') return !node.isTextblock;
        const text = node.textBetween(0, node.content.size, '', leaf => leaf.type.name === 'hardbreak' ? ' ' : leaf.attrs.alt ?? leaf.attrs.value ?? '');
        const id = idFor(text);
        const element = view.nodeDOM(pos);
        if (element instanceof HTMLElement) richTargets.set(id, element);
        return false;
      });
    });
    richHeadings = headings.filter(heading => richTargets.has(heading.id));
  }
  $('heading-count').textContent = String(headings.length);
  const nav = $('outline');
  nav.replaceChildren();
  if (!headings.length) {
    const empty = document.createElement('p');
    empty.className = 'sidebar-empty';
    empty.textContent = '标题会出现在这里。\n输入 # 和空格，写下第一个标题。';
    nav.append(empty);
  }
  headings.forEach(heading => {
    const button = document.createElement('button');
    button.dataset.headingId = heading.id;
    button.className = `outline-item level-${heading.level}`;
    button.style.setProperty('--level', String(Math.min(heading.level - 1, 3)));
    button.title = heading.text;
    const marker = document.createElement('span');
    marker.className = 'outline-marker';
    marker.textContent = String(heading.level).padStart(2, '0');
    const label = document.createElement('span');
    label.textContent = heading.text;
    button.append(marker, label);
    button.onclick = () => jumpToHeading(heading);
    nav.append(button);
  });
  highlightHeading(selectedHeading && headingById.has(selectedHeading) ? selectedHeading : headings[0]?.id);
}

function highlightHeading(id: string | undefined) {
  selectedHeading = id;
  for (const button of $('outline').querySelectorAll('button')) button.classList.toggle('active', button.dataset.headingId === id);
}

// 两种视图都滚动外层 editor-scroll。对源码使用 CodeMirror 的高度树，
// 不依赖虚拟列表是否已把对应行挂载到 DOM；对正文使用实际标题节点。
function headingTop(heading: Heading) {
  const scroll = $('editor-scroll');
  let top: number;
  if (sourceMode) {
    const line = source.state.doc.line(Math.min(heading.line, source.state.doc.lines));
    top = source.documentTop + source.lineBlockAt(line.from).top;
  } else {
    const target = richTargets.get(heading.id);
    if (!target) return undefined;
    top = target.getBoundingClientRect().top;
  }
  return scroll.scrollTop + top - scroll.getBoundingClientRect().top - 16;
}

function capturePosition(): ReadingPosition {
  const scroll = $('editor-scroll');
  const targets = sourceMode ? headings : richHeadings;
  let lo = 0, hi = targets.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (headingTop(targets[mid])! <= scroll.scrollTop + 1) lo = mid + 1;
    else hi = mid;
  }
  const previous = targets[lo - 1], next = targets[lo];
  const start = previous ? headingTop(previous)! : 0;
  const end = next ? headingTop(next)! : scroll.scrollHeight - scroll.clientHeight;
  const fraction = Math.max(0, Math.min(1, (scroll.scrollTop - start) / Math.max(1, end - start)));
  return { previous: previous?.id, next: next?.id, fraction };
}

function restorePosition(position: ReadingPosition) {
  const scroll = $('editor-scroll');
  const previous = headingById.get(position.previous ?? '');
  const next = headingById.get(position.next ?? '');
  const start = previous ? headingTop(previous) ?? 0 : 0;
  const end = (next && headingTop(next)) ?? scroll.scrollHeight - scroll.clientHeight;
  scroll.scrollTo({ top: start + position.fraction * (end - start), behavior: 'instant' });
}

function jumpToHeading(heading: Heading) {
  if (outlineMarkdown !== currentMarkdown) refreshDocument();
  const target = headingById.get(heading.id);
  if (!target || headingTop(target) === undefined) { toast('找不到这个标题'); return; }
  readingHistory.push(capturePosition());
  if (readingHistory.length > 40) readingHistory.shift();
  $('reading-back').hidden = false;
  pendingPosition = undefined;
  if (sourceMode) {
    const line = source.state.doc.line(target.line);
    source.dispatch({ selection: { anchor: line.from } });
    source.focus();
  }
  restorePosition({ previous: target.id, fraction: 0 });
  highlightHeading(target.id);
}

$('reading-back').onclick = () => {
  const previous = readingHistory.pop();
  pendingPosition = undefined;
  if (previous) restorePosition(previous);
  $('reading-back').hidden = !readingHistory.length;
};

$('editor-scroll').addEventListener('scroll', () => {
  if (!source || !headings.length || pendingPosition) return;
  const current = headingById.get(selectedHeading ?? '');
  const top = current && headingTop(current);
  const scroll = $('editor-scroll');
  if (top !== undefined && top >= scroll.scrollTop - 1 && top < scroll.scrollTop + scroll.clientHeight - 16) return;
  const id = capturePosition().previous ?? headings[0]?.id;
  if (id !== selectedHeading) highlightHeading(id);
}, { passive: true });

function syncRich() {
  if (richMarkdown === currentMarkdown) return;
  const previous = suppressChanges;
  suppressChanges = true;
  try {
    // 另一模式修改后建立新的历史基线，避免撤销跨过外部替换而抹去新内容。
    crepe.editor.action(replaceAll(editorBody(currentMarkdown), true));
    richMarkdown = currentMarkdown;
  } finally { suppressChanges = previous; }
}

function toggleSource() {
  if (currentMarkdown !== outlineMarkdown) refreshDocument();
  const position = { ...(pendingPosition ?? capturePosition()) };
  pendingPosition = position;
  if (!sourceMode) {
    // 仅查看另一模式时保留已有历史和选区，不创建整篇替换的撤销步骤。
    if (source.state.doc.toString() !== withLineEnding(currentMarkdown, '\n')) source.setState(makeSourceState(currentMarkdown));
  } else syncRich();
  sourceMode = !sourceMode;
  $('rich-editor').hidden = sourceMode;
  $('source-editor').hidden = !sourceMode;
  $('source-toggle').classList.toggle('active', sourceMode);
  $('source-toggle').setAttribute('aria-pressed', String(sourceMode));
  $('source-toggle').querySelector('span')!.textContent = sourceMode ? '正文' : '源码';
  $('mode-label').textContent = sourceMode ? 'SOURCE CODE' : 'MARKDOWN';
  $('status-mode').firstChild!.textContent = sourceMode ? '源码模式 ' : '即时渲染 ';
  document.body.classList.toggle('source-mode', sourceMode);
  requestAnimationFrame(() => {
    if (pendingPosition !== position) return;
    if (sourceMode) { source.requestMeasure(); source.focus(); }
    else crepe.editor.action(ctx => {
      const view = ctx.get(editorViewCtx);
      if (readingMode) view.dom.focus({ preventScroll: true }); else view.focus();
    });
    refreshDocument();
    updateSearch();
    restorePosition(position);
    // 滚入虚拟窗口后 CodeMirror 才能实测折行高度，再用同一章节校准一次。
    requestAnimationFrame(() => {
      if (pendingPosition !== position) return;
      restorePosition(position);
      pendingPosition = undefined;
    });
  });
}

function setDocumentState(payload: { name: string; dirty: boolean; path?: string; status?: string }) {
  const previousPath = currentPath;
  currentName = payload.name;
  if (payload.path !== undefined) currentPath = payload.path;
  $('document-name').textContent = currentName;
  $('document-name').title = currentPath || '尚未保存到文件';
  $('dirty-dot').hidden = !payload.dirty;
  $('save-status').textContent = payload.status || (payload.dirty ? '草稿已暂存' : currentPath ? '文件已保存' : '已就绪');
  document.title = `${currentName} — moye`;
  if (previousPath !== currentPath) renderFiles();
}

function loadDocument(payload: DocumentPayload) {
  documentGeneration = payload.generation ?? 0;
  clearTimeout(outlineTimer);
  currentMarkdown = payload.content;
  richMarkdown = payload.content;
  documentLineEnding = lineEndingOf(payload.content);
  suppressChanges = true;
  source.setState(makeSourceState(payload.content));
  crepe.editor.action(replaceAll(editorBody(payload.content), true));
  $('editor-scroll').scrollTo({ top: 0, behavior: 'instant' });
  selectedHeading = undefined;
  pendingPosition = undefined;
  richTargets.clear();
  richHeadings = [];
  readingHistory.length = 0;
  $('reading-back').hidden = true;
  setDocumentState({ ...payload, path: payload.path || '', dirty: payload.dirty || false, status: payload.recovered ? '已恢复上次草稿' : undefined });
  suppressChanges = false;
  refreshDocument();
  updateSearch();
}

// 记住视口上沿的源码行或正文块。外部在前面插入内容时，同一段仍停在原处。
function rememberReloadPosition(): () => void {
  const scroll = $('editor-scroll');
  const oldTop = scroll.scrollTop;
  const restoreTop = (top: number) => scroll.scrollTo({ top, behavior: 'instant' });
  if (!oldTop) return () => restoreTop(0);
  const viewportTop = scroll.getBoundingClientRect().top;

  function closestIndex(index: number, text: string, count: number, textAt: (i: number) => string) {
    const fallback = Math.min(index, count - 1);
    for (let distance = 0; distance < count; distance++) {
      const before = fallback - distance, after = fallback + distance;
      if (before >= 0 && textAt(before) === text) return before;
      if (distance && after < count && textAt(after) === text) return after;
    }
    return fallback;
  }

  if (sourceMode) {
    const block = source.lineBlockAtHeight(viewportTop - source.documentTop);
    const original = source.state.doc;
    let line = original.lineAt(block.from);
    while (!line.text && line.number < original.lines) line = original.line(line.number + 1);
    const offset = (source.coordsAtPos(line.from)?.top ?? source.documentTop + source.lineBlockAt(line.from).top) - viewportTop;
    const lineHeight = source.defaultLineHeight;
    return () => {
      const doc = source.state.doc;
      const index = closestIndex(line.number - 1, line.text, doc.lines, i => doc.line(i + 1).text);
      // 新状态首次布局使用估计行高，先用原视口定位，再用实际渲染行的边界校准。
      restoreTop(oldTop + (index + 1 - line.number) * lineHeight);
      const start = doc.line(index + 1).from;
      source.requestMeasure({
        read: view => view.coordsAtPos(start)?.top,
        write: top => {
          if (top !== undefined && sourceMode && source.state.doc === doc) {
            restoreTop(scroll.scrollTop + top - viewportTop - offset);
          }
        },
      });
    };
  }

  const blocks = $('rich-editor').querySelector('.ProseMirror')!.children;
  const index = Array.from(blocks).findIndex(el => el.getBoundingClientRect().bottom > viewportTop);
  if (index < 0) return () => restoreTop(oldTop);
  const text = blocks[index].textContent || '';
  const offset = blocks[index].getBoundingClientRect().top - viewportTop;
  return () => {
    const current = $('rich-editor').querySelector('.ProseMirror')!.children;
    const target = current[closestIndex(index, text, current.length, i => current[i].textContent || '')];
    restoreTop(target ? scroll.scrollTop + target.getBoundingClientRect().top - viewportTop - offset : oldTop);
  };
}

function reloadDocument(content: string, baseline: string, generation: number) {
  if (generation !== documentGeneration || currentMarkdown !== baseline) return false;
  const composing = sourceMode ? source.composing : crepe.editor.action(ctx => ctx.get(editorViewCtx).composing);
  if (composing) {
    document.addEventListener('compositionend', () => setTimeout(() => native('checkDisk', { generation }), 0), { once: true });
    return false;
  }
  const restore = rememberReloadPosition();
  loadDocument({ content, name: currentName, path: currentPath, generation: generation + 1 });
  restore();
  native('diskReloaded', { generation: documentGeneration });
  return true;
}

function renderFiles() {
  const list = $('files');
  list.replaceChildren();
  if (!fileEntries.length) {
    const empty = document.createElement('p');
    empty.className = 'sidebar-empty';
    empty.textContent = '打开一个文件或文件夹，\n让文字有个自己的位置。';
    list.append(empty);
  }
  const more = $('more-files');
  more.hidden = fileEntries.length <= fileLimit;
  more.textContent = more.hidden ? '' : `已显示 ${fileLimit} / ${fileEntries.length} · 加载更多`;
  for (const file of fileEntries.slice(0, fileLimit)) {
    const button = document.createElement('button');
    button.className = 'file-item';
    button.classList.toggle('active', file.path === currentPath);
    button.title = file.path;
    const icon = document.createElement('span');
    icon.textContent = 'md';
    icon.className = 'file-extension';
    const name = document.createElement('span');
    name.textContent = file.relative || file.name;
    button.append(icon, name);
    button.onclick = event => { if (!event.ctrlKey) native('openPath', { path: file.path }); };
    if (window.webkit) {
      const showMenu = (x: number, y: number) => native('fileContextMenu', { path: file.path, x, y });
      button.setAttribute('aria-haspopup', 'menu');
      button.oncontextmenu = event => {
        event.preventDefault();
        showMenu(event.clientX, event.clientY);
      };
      button.onkeydown = event => {
        if (event.key !== 'ContextMenu' && !(event.shiftKey && event.key === 'F10')) return;
        event.preventDefault();
        const row = button.getBoundingClientRect();
        showMenu(row.left + row.width / 2, row.top + row.height / 2);
      };
    }
    list.append(button);
  }
}

function showFind() {
  $('find-bar').hidden = false;
  const input = $<HTMLInputElement>('find-input');
  input.focus();
  input.select();
}

function renderSearchCount() {
  const index = activeSearchRange ? matches.findIndex(m => m.from === activeSearchRange!.from && m.to === activeSearchRange!.to) : -1;
  if (index < 0) activeSearchRange = undefined;
  $('find-result').textContent = !searchTerm ? '' : index < 0 ? `${matches.length} 处` : `${index + 1} / ${matches.length}`;
}

function updateSourceMatches(state: EditorState) {
  matches = [];
  const query = getSearchQuery(state);
  if (query.valid && searchTerm) {
    const cursor = query.getCursor(state);
    for (let step = cursor.next(); !step.done; step = cursor.next()) matches.push(step.value);
  }
  renderSearchCount();
}

function updateSearch() {
  searchTerm = $<HTMLInputElement>('find-input').value;
  activeSearchRange = undefined;
  if (sourceMode) {
    source.dispatch({ effects: setSearchQuery.of(new SearchQuery({ search: searchTerm, literal: true })) });
    updateSourceMatches(source.state);
  } else {
    crepe.editor.action(ctx => { const view = ctx.get(editorViewCtx); view.dispatch(view.state.tr.setMeta('moyeSearch', true)); });
    renderSearchCount();
  }
}

function moveMatch(direction: number) {
  if (!matches.length) return;
  const selection = sourceMode ? source.state.selection.main : crepe.editor.action(ctx => ctx.get(editorViewCtx).state.selection);
  let index: number;
  if (direction > 0) {
    index = matches.findIndex(m => m.from >= selection.to);
    if (index < 0) index = 0;
  } else {
    index = matches.length - 1;
    while (index >= 0 && matches[index].to > selection.from) index--;
    if (index < 0) index = matches.length - 1;
  }
  const match = matches[index];
  activeSearchRange = match;
  if (sourceMode) {
    source.dispatch({ selection: { anchor: match.from, head: match.to }, scrollIntoView: true });
  } else {
    crepe.editor.action(ctx => {
      const view = ctx.get(editorViewCtx);
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, match.from, match.to)).scrollIntoView());
    });
  }
  renderSearchCount();
}

function toast(message: string) {
  $('toast').textContent = message;
  $('toast').classList.add('visible');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => $('toast').classList.remove('visible'), 2800);
}

function applyZoom(value: number) {
  zoom = Math.max(75, Math.min(150, value));
  document.documentElement.style.setProperty('--editor-font-size', `${17 * zoom / 100}px`);
  document.documentElement.style.setProperty('--navigation-scale', String(Math.max(1, zoom / 100)));
  $('zoom-button').textContent = `${zoom}%`;
  localStorage.setItem('moye-zoom', String(zoom));
}

function setTheme(dark: boolean) {
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
  localStorage.setItem('moye-theme', dark ? 'dark' : 'light');
  native('theme', { dark });
}

function command(name: string) {
  switch (name) {
    case 'source': toggleSource(); break;
    case 'sidebar': changeSidebar($('files-panel').hidden ? 'outline' : 'files', !document.body.classList.contains('sidebar-hidden')); break;
    case 'focus': {
      const active = document.body.classList.toggle('focus-mode');
      $('focus-toggle').classList.toggle('active', active);
      $('focus-toggle').setAttribute('aria-pressed', String(active));
      toast(active ? '专注模式 · 按 ⌘⇧F 退出' : '已退出专注模式');
      break;
    }
    case 'typewriter': {
      const active = document.body.classList.toggle('typewriter-mode');
      $('typewriter-check').textContent = active ? '✓' : '';
      toast(active ? '已开启打字机模式' : '已关闭打字机模式');
      break;
    }
    case 'theme': setTheme(document.documentElement.dataset.theme !== 'dark'); break;
    case 'find': showFind(); break;
    case 'findNext': moveMatch(1); break;
    case 'zoomIn': applyZoom(zoom + 10); break;
    case 'zoomOut': applyZoom(zoom - 10); break;
    case 'zoomReset': applyZoom(100); break;
    case 'help': $<HTMLDialogElement>('help-dialog').showModal(); break;
    case 'bold': format('bold'); break;
    case 'italic': format('italic'); break;
    case 'link': format('link'); break;
  }
  setMoreMenu(false);
}

function setMoreMenu(open: boolean) {
  $('more-menu').hidden = !open;
  $('more-button').setAttribute('aria-expanded', String(open));
}

function setReadingMode(reading: boolean) {
  if (!source || readingMode === reading) return;
  readingMode = reading;
  crepe.setReadonly(reading);
  // 仅重设访问权限，不重建编辑器或写入历史。
  source.dispatch({ effects: sourceAccess.reconfigure(sourceAccessRules(reading)) });
  document.body.classList.toggle('reading-mode', reading);
  $('read-mode').setAttribute('aria-pressed', String(reading));
  $('edit-mode').setAttribute('aria-pressed', String(!reading));
  if (sourceMode) source.contentDOM.focus({ preventScroll: true });
  else crepe.editor.action(ctx => ctx.get(editorViewCtx).dom.focus({ preventScroll: true }));
}

function format(kind: string) {
  if (readingMode) return;
  if (sourceMode) {
    const range = source.state.selection.main;
    const text = source.state.sliceDoc(range.from, range.to) || '文字';
    const replacement = kind === 'bold' ? `**${text}**` : kind === 'italic' ? `*${text}*` : `[${text}](https://)`;
    source.dispatch({ changes: { from: range.from, to: range.to, insert: replacement }, selection: { anchor: range.from, head: range.from + replacement.length } });
    source.focus();
  } else if (kind === 'link') {
    crepe.editor.action(callCommand(toggleLinkCommand.key));
  } else {
    crepe.editor.action(callCommand(kind === 'bold' ? toggleStrongCommand.key : toggleEmphasisCommand.key));
    crepe.editor.action(ctx => ctx.get(editorViewCtx).focus());
  }
}

function makeSourceState(content: string) {
  return EditorState.create({ doc: content, extensions: [
    sourceAccess.of(sourceAccessRules(readingMode)),
    lineNumbers(), highlightActiveLine(), history(), markdown(), syntaxHighlighting(defaultHighlightStyle), search(),
    keymap.of([indentWithTab, ...defaultKeymap, ...historyKeymap]), EditorView.lineWrapping,
    EditorView.contentAttributes.of({ 'aria-label': 'Markdown 源码' }),
    EditorView.updateListener.of(update => {
      if (!sourceMode || !searchTerm || !update.docChanged) return;
      if (activeSearchRange) activeSearchRange = { from: update.changes.mapPos(activeSearchRange.from, 1), to: update.changes.mapPos(activeSearchRange.to, -1) };
      updateSourceMatches(update.state);
    }),
    EditorView.updateListener.of(update => { if (update.docChanged && sourceMode && !suppressChanges) changed(withLineEnding(update.state.doc.toString(), documentLineEnding)); }),
  ] });
}

function exportHTML(): string;
function exportHTML(imageMarker: string): { parts: string[]; sources: string[] };
function exportHTML(imageMarker?: string) {
  const fragment = document.createElement('template');
  fragment.innerHTML = documentHTML(crepe.editor, sourceMode ? currentMarkdown : undefined);
  fragment.content.querySelectorAll('li[data-item-type="task"]').forEach(item => {
    (item as HTMLElement).style.listStyle = 'none';
    const checkbox = document.createElement('input');
    checkbox.type = 'checkbox'; checkbox.disabled = true;
    if (item.getAttribute('data-checked') === 'true') checkbox.setAttribute('checked', '');
    checkbox.style.marginRight = '8px';
    (item.querySelector('p') || item).prepend(checkbox);
  });
  // 相对图片仅交给原生层读取；按当次生成的图片属性占位拆分，绝不替换正文或链接里的路径。
  const sources: string[] = [];
  if (imageMarker) {
    for (const image of fragment.content.querySelectorAll('img[src]')) {
      const src = image.getAttribute('src')!;
      if (/^(?:data:image\/|https?:\/\/)/i.test(src)) continue;
      sources.push(src);
      image.setAttribute('src', imageMarker);
    }
  }
  const content = fragment.innerHTML;
  const title = currentName.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
  const html = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="generator" content="moye"><title>${title}</title><style>body{max-width:760px;margin:64px auto;padding:0 32px;font:17px/1.9 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;color:#2c302d}h1,h2,h3{line-height:1.4;margin-top:1.8em}h1{font-size:2em}a{color:#547663}blockquote{border-left:3px solid #8ca390;margin:24px 0;padding:4px 24px;background:#f5f7f4;color:#657067}pre{padding:22px;background:#f4f5f3;border-radius:8px;overflow:auto}code{font-family:Menlo,monospace;font-size:.85em}p code{background:#f0f2ee;padding:3px 5px;border-radius:4px}table{border-collapse:collapse;width:100%}td,th{border:1px solid #ddd;padding:10px 14px;text-align:left}th{background:#f5f6f3}img{max-width:100%}hr{border:0;border-top:1px solid #ddd;margin:36px 0}li{margin:5px 0}@media print{body{margin:0;max-width:none;font-size:11pt}pre,blockquote,tr{break-inside:avoid}h1,h2,h3{break-after:avoid}}</style></head><body>${content}</body></html>`;
  return imageMarker ? { parts: html.split(` src="${imageMarker}"`), sources } : html;
}

function browserAction(action: string, data: Record<string, unknown>) {
  if (action === 'new') loadDocument({ content: '', name: '未命名.md' });
  if (action === 'save' || action === 'saveAs' || action === 'exportHTML') {
    const html = action === 'exportHTML';
    const blob = new Blob([html ? exportHTML() : currentMarkdown], { type: html ? 'text/html' : 'text/markdown' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a'); link.href = url; link.download = safeFilename(currentName.replace(/\.md$/, '')) + (html ? '.html' : '.md'); link.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
    toast(html ? '已导出 HTML' : '已下载 Markdown');
  }
  if (action === 'open') {
    const input = document.createElement('input'); input.type = 'file'; input.accept = '.md,.markdown,.txt';
    input.onchange = async () => { const file = input.files?.[0]; if (file) loadDocument({ content: await file.text(), name: file.name }); }; input.click();
  }
  if (action === 'exportPDF') { window.moye.preparePrint(); window.print(); }
  if (action === 'openFolder') toast('文件夹功能请在 macOS 桌面应用中使用');
  if (action === 'ready') {
    const draft = localStorage.getItem('moye-browser-draft');
    if (draft) loadDocument({ content: draft, name: '未命名.md', dirty: true, recovered: true });
  }
  void data;
}

const buttons: Record<string, () => void> = {
  'read-mode': () => setReadingMode(true), 'edit-mode': () => setReadingMode(false),
  'more-files': () => { const previous = fileLimit; fileLimit += filePageSize; renderFiles(); $('files').querySelectorAll('button')[previous]?.focus(); },
  'new-doc': () => native('new'), 'open-file': () => native('open'), 'open-folder': () => native('openFolder'),
  'save-file': () => native('save'), 'toggle-sidebar': () => command('sidebar'), 'source-toggle': toggleSource,
  'focus-toggle': () => command('focus'), 'theme-toggle': () => command('theme'), 'help': () => command('help'),
  'close-help': () => $<HTMLDialogElement>('help-dialog').close(), 'status-mode': toggleSource,
  'zoom-button': () => applyZoom(zoom >= 130 ? 90 : zoom + 10), 'find-prev': () => moveMatch(-1), 'find-next': () => moveMatch(1),
  'find-close': () => { $('find-bar').hidden = true; $<HTMLInputElement>('find-input').value = ''; updateSearch(); },
  'more-button': () => setMoreMenu($('more-menu').hidden),
};
Object.entries(buttons).forEach(([id, handler]) => $(id).onclick = handler);
function showSidebar(panel: 'outline' | 'files', hidden: boolean) {
  document.body.classList.toggle('sidebar-hidden', hidden);
  $('toggle-sidebar').setAttribute('aria-expanded', String(!hidden));
  $('outline-panel').hidden = panel !== 'outline';
  $('files-panel').hidden = panel !== 'files';
  document.querySelectorAll<HTMLElement>('[data-tab]').forEach(tab => {
    const selected = tab.dataset.tab === panel;
    tab.classList.toggle('active', selected);
    tab.setAttribute('aria-selected', String(selected));
  });
}
function changeSidebar(panel: 'outline' | 'files', hidden: boolean) {
  showSidebar(panel, hidden);
  if (window.webkit) native('sidebarState', { panel, hidden });
}
document.querySelectorAll<HTMLButtonElement>('[data-tab]').forEach(button => {
  button.onclick = () => changeSidebar(button.dataset.tab === 'files' ? 'files' : 'outline', false);
});
document.querySelectorAll<HTMLButtonElement>('[data-action]').forEach(button => button.onclick = () => { setMoreMenu(false); native(button.dataset.action!); });
document.querySelectorAll<HTMLButtonElement>('[data-command]').forEach(button => button.onclick = () => command(button.dataset.command!));
$<HTMLInputElement>('find-input').oninput = updateSearch;
$<HTMLInputElement>('find-input').onkeydown = event => { if (event.key === 'Enter') { event.preventDefault(); moveMatch(event.shiftKey ? -1 : 1); } };
document.addEventListener('click', event => { if (!(event.target as HTMLElement).closest('#more-menu,#more-button')) setMoreMenu(false); });
document.addEventListener('keydown', event => {
  if (event.key === 'Escape') {
    setMoreMenu(false);
    if (!$('find-bar').hidden) buttons['find-close']();
    else if (document.body.classList.contains('focus-mode')) command('focus');
  }
  if (!event.metaKey || event.isComposing) return;
  const key = event.key.toLowerCase();
  const actions: Record<string, () => void> = {
    n: () => native('new'), o: () => native('open'), s: () => native(event.shiftKey ? 'saveAs' : 'save'),
    '/': toggleSource, f: () => command(event.shiftKey ? 'focus' : 'find'),
    l: () => { if (event.shiftKey) command('sidebar'); }, '+': () => applyZoom(zoom + 10), '=': () => applyZoom(zoom + 10), '-': () => applyZoom(zoom - 10), '0': () => applyZoom(100),
  };
  if (actions[key] && (key !== 'l' || event.shiftKey)) { event.preventDefault(); actions[key](); }
});
document.addEventListener('selectionchange', () => {
  if (readingMode || !document.body.classList.contains('typewriter-mode') || sourceMode) return;
  const selection = window.getSelection();
  if (!selection?.isCollapsed || !selection.rangeCount || !$('rich-editor').contains(selection.anchorNode)) return;
  const rect = selection.getRangeAt(0).getBoundingClientRect();
  const scrollRect = $('editor-scroll').getBoundingClientRect();
  if (rect.height) $('editor-scroll').scrollBy({ top: rect.top - scrollRect.top - scrollRect.height * .45, behavior: 'smooth' });
});

window.moye = {
  load: loadDocument, reload: reloadDocument, state: setDocumentState, sidebar: showSidebar,
  files: (files, folder) => {
    const label = folder || '最近打开';
    if (!files.length || $('folder-label').textContent !== label) fileLimit = filePageSize;
    fileEntries = files;
    $('folder-label').textContent = label;
    renderFiles();
  },
  command, toast, exportHTML,
  preparePrint: () => { if (sourceMode) syncRich(); },
  debugState: () => ({ ready: true, sourceMode, markdown: currentMarkdown, richMarkdown, name: currentName, path: currentPath, stats: documentStats(currentMarkdown), headings: headings.length, editor: !!document.querySelector('.ProseMirror'), sourceUndoDepth: sourceUndoDepth(source.state), richUndoDepth: crepe.editor.action(ctx => richUndoDepth(ctx.get(editorViewCtx).state)) }),
};
window.__moyeWelcome = welcome;

async function start() {
  await crepe.create();
  source = new EditorView({ state: makeSourceState(welcome), parent: $('source-editor') });
  applyZoom(zoom);
  refreshDocument();
  suppressChanges = false;
  native('ready', { welcome, dark: document.documentElement.dataset.theme === 'dark' });
}
start().catch(error => { console.error(error); native('error', { message: String(error) }); $('rich-editor').textContent = '编辑器启动失败，请关闭窗口后重试。'; });
