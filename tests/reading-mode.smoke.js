// WKWebView.callAsyncJavaScript 的函数体。仅在已就绪、可见的独立测试标签运行。
const $ = s => document.querySelector(s);
const state = () => window.moye.debugState();
const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
const settle = async () => { await frame(); await frame(); };
const checks = {};
const read = () => $('#read-mode').click();
const edit = () => $('#edit-mode').click();
const source = async () => { $('#source-toggle').click(); await settle(); };
const scroll = $('#editor-scroll');
const selection = window.getSelection();
function selectText(node) {
  const range = document.createRange(); range.selectNodeContents(node);
  selection.removeAllRanges(); selection.addRange(range);
}
function attemptWrites(root) {
  root.focus();
  document.execCommand('insertText', false, '不应写入');
  const blocked = ['beforeinput', 'paste', 'cut', 'drop'].every(type =>
    !root.dispatchEvent(new Event(type, { bubbles: true, cancelable: true })));
  for (const kind of ['bold', 'italic', 'link']) window.moye.command(kind);
  document.execCommand('undo');
  return blocked;
}
edit();
if (state().sourceMode) await source();
const fixture = '# 只读检查\n\n青竹正文\n\n- [ ] 未完成\n\n```js\nlet sample = 1;\n```\n\n' + '用于翻页的正文。\n\n'.repeat(80);
window.moye.load({ name: '阅读模式检查.md', content: fixture });
await settle();
const rich = $('.ProseMirror');
read();
checks.readingControl = $('#read-mode').getAttribute('aria-pressed') === 'true' && $('#edit-mode').getAttribute('aria-pressed') === 'false' && !rich.isContentEditable;
selectText(rich.querySelector('h1'));
await settle();
checks.readingTextSelectable = selection.toString() === '只读检查';
// 允许系统原生复制或编辑器提供准确的剪贴板数据，不读写系统剪贴板。
const transfer = new DataTransfer();
const copy = new ClipboardEvent('copy', { bubbles: true, cancelable: true, clipboardData: transfer });
checks.readingCopy = rich.dispatchEvent(copy) || transfer.getData('text/plain').includes('只读检查');
const task = rich.querySelector('.label-wrapper');
task.dispatchEvent(new Event('pointerdown', { bubbles: true, cancelable: true }));
const blocked = attemptWrites(rich) && attemptWrites(rich.querySelector('.cm-content'));
await settle();
checks.readingBlocksRichWrites = blocked && !!task.querySelector('.unchecked') && state().markdown === fixture && state().richUndoDepth === 0 && $('#dirty-dot').hidden;
window.moye.command('find');
const input = $('#find-input'); input.value = '青竹'; input.dispatchEvent(new Event('input'));
$('#find-next').click();
checks.readingFind = !!rich.querySelector('.search-match') && $('#find-result').textContent.includes('1');
$('#find-close').click();
rich.focus(); scroll.scrollTo({ top: 0, behavior: 'instant' });
const pageKey = (target, shiftKey) => target.dispatchEvent(new KeyboardEvent('keydown', { key: ' ', shiftKey, bubbles: true, cancelable: true }));
checks.readingSpacePage = !pageKey(rich, false) && scroll.scrollTop > scroll.clientHeight / 2 && !pageKey(rich, true) && scroll.scrollTop < 2;
await source();
const cm = $('#source-editor .cm-content');
checks.readingBlocksSourceWrites = !cm.isContentEditable && attemptWrites(cm) && state().markdown === fixture && state().sourceUndoDepth === 0;
edit();
window.moye.command('bold');
const edited = state();
checks.editRestoresSource = cm.isContentEditable && edited.markdown !== fixture && edited.sourceUndoDepth > 0;
read(); await source(); await source();
attemptWrites(cm);
checks.readingPreservesSourceHistory = state().markdown === edited.markdown && state().sourceUndoDepth === edited.sourceUndoDepth;
edit(); await source();
rich.focus(); selectText([...rich.querySelectorAll('p')].find(p => p.textContent.includes('用于翻页')));
document.execCommand('insertText', false, '恢复编辑'); await settle();
const richEdit = state();
read(); attemptWrites(rich); await source(); await source(); edit();
checks.readingPreservesRichHistory = richEdit.markdown.includes('恢复编辑') && richEdit.richUndoDepth > 0 && state().markdown === richEdit.markdown && state().richUndoDepth === richEdit.richUndoDepth;
return checks;
