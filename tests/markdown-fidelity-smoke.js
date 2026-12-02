// WKWebView.callAsyncJavaScript 函数体。在可编辑的隔离测试标签执行，返回逐项布尔值。
const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
const markdown = () => window.moye.debugState().markdown;
const rich = document.querySelector('.ProseMirror');
async function changeMode() {
  window.moye.command('source');
  await frame();
  await frame();
}
async function append(element, text) {
  element.closest('[contenteditable="true"]').focus();
  const range = document.createRange();
  range.selectNodeContents(element);
  range.collapse(false);
  const selection = getSelection();
  selection.removeAllRanges();
  selection.addRange(range);
  document.execCommand('insertText', false, text);
  await frame();
}
const checks = {};
if (window.moye.debugState().sourceMode) await changeMode();
const fixture = [
  '---', 'title: "发布手册"  # 注释', 'tags: [qa, markdown]', '---', '',
  '查看[手册][MiXeD] 和 [MiXeD][]。', '',
  '  [MiXeD]:   <./guide.md>', '    "多行标题"   ', '[reserve]: ./future.md  ', '',
  '末段。',
].join('\r\n');
window.moye.load({ name: 'CRLF-引用.md', content: fixture });
await frame();
checks.referenceLinkVisible = [...rich.querySelectorAll('a')].filter(a => a.getAttribute('href') === './guide.md' && a.title === '多行标题').length === 2;
await changeMode();
await changeMode();
checks.modeSwitchPreservesOriginal = markdown() === fixture;
await append([...rich.querySelectorAll('p')].find(p => p.textContent === '末段。'), '甲');
checks.richEditPreservesExactBytes = markdown() === fixture + '甲';
await changeMode();
const sourceLine = [...document.querySelectorAll('#source-editor .cm-line')].find(p => p.textContent === '末段。甲');
await append(sourceLine, '乙');
checks.sourceEditPreservesCRLF = markdown() === fixture + '甲乙';
const undoDepth = window.moye.debugState().sourceUndoDepth;
await changeMode();
await changeMode();
checks.viewingCRLFPreservesSourceUndo = undoDepth > 0 && window.moye.debugState().sourceUndoDepth === undoDepth;
await changeMode();
await append([...rich.querySelectorAll('p')].find(p => p.textContent === '末段。甲乙'), '丙');
checks.richReloadPreservesExactBytes = markdown() === fixture + '甲乙丙';
const lf = '前一行\n后一行\n\n末段。\n';
window.moye.load({ name: 'LF.md', content: lf });
await frame();
await append([...rich.querySelectorAll('p')].find(p => p.textContent === '末段。'), '丁');
checks.nextDocumentUsesOwnLineEnding = markdown() === lf.replace('末段。', '末段。丁');
window.moye.load({ name: '源码查找.md', content: '青竹\n\n青竹\n\n青竹\n\n末段。' });
await changeMode();
window.moye.command('find');
const find = document.querySelector('#find-input');
find.value = '青竹';
find.dispatchEvent(new Event('input'));
const count = document.querySelector('#find-result');
document.querySelector('#find-prev').click();
checks.sourceSearchReverse = count.textContent === '3 / 3';
document.querySelector('#find-next').click();
checks.sourceSearchForward = count.textContent === '1 / 3';
await append([...document.querySelectorAll('#source-editor .cm-line')].find(p => p.textContent === '末段。'), '青竹');
checks.sourceSearchCountFollowsEdit = count.textContent === '1 / 4';
document.querySelector('#find-close').click();
await changeMode();
return checks;
