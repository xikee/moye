// 在已就绪、有布局尺寸的 WKWebView 里检查真实标题与源码行的位置。
if (!document.querySelector('#editor-scroll').clientHeight) throw new Error('导航测试缺少布局视口');
const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
async function settle() { for (let i = 0; i < 5; i++) await frame(); }
const $ = selector => document.querySelector(selector);
const scroll = $('#editor-scroll');
const checks = {};
if (window.moye.debugState().sourceMode) { window.moye.command('source'); await settle(); }
const padding = Array.from({ length: 18 }, (_, i) => `间隔段落 ${i}。`).join('\n\n');
const fixture = `# 导航\n\n[安装](#安装)\n\n> ## 引用里的配置\n\n${padding}\n\n## C#\n\n## file_name\n\n## 安装\n\n${padding}\n\n## 安装\n\n${padding}\n\n## 结尾\n\n${padding}`;
window.moye.load({ name: '目录定位.md', content: fixture });
await settle();
const buttons = [...document.querySelectorAll('#outline button')];
const rendered = [...document.querySelectorAll('.ProseMirror h1, .ProseMirror h2')];
const labels = ['导航', '引用里的配置', 'C#', 'file_name', '安装', '安装', '结尾'];
checks.outlineLabels = labels.length === buttons.length && labels.every((text, i) => buttons[i].title === text);
const nearTop = element => !!element && Math.abs(element.getBoundingClientRect().top - scroll.getBoundingClientRect().top - 16) < 6;
checks.outlineDistinctTargets = rendered.length === labels.length && [1, 2, 3, 4, 5, 6].every(i => {
  buttons[i]?.click();
  return rendered[i].textContent === labels[i] && nearTop(rendered[i]) && buttons[i].classList.contains('active');
});
window.moye.load({ name: '同文锚点.md', content: fixture });
await settle();
scroll.scrollTo({ top: 35, behavior: 'instant' });
const before = scroll.scrollTop;
const link = $('.ProseMirror a');
link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, metaKey: true }));
await settle();
checks.sameDocumentAnchor = nearTop([...document.querySelectorAll('.ProseMirror h2')].find(h => h.textContent === '安装'));
$('#reading-back').click();
await settle();
checks.anchorBack = Math.abs(scroll.scrollTop - before) < 4 && $('#reading-back').hidden;

const long = longDocument;
window.moye.load({ name: '80 节模式切换.md', content: long });
await settle();
const section = n => [...document.querySelectorAll('.ProseMirror h2')].find(h => h.textContent === `第 ${n} 节`);
const visible = element => { if (!element) return false; const r = element.getBoundingClientRect(), s = scroll.getBoundingClientRect(); return r.top >= s.top - 2 && r.top < s.bottom; };
const outlineButton = n => [...document.querySelectorAll('#outline button')].find(b => b.title === `第 ${n} 节`);
outlineButton(60).click();
await settle();
const historyBefore = window.moye.debugState();
window.moye.command('source');
await settle();
const sourceHeading = n => [...document.querySelectorAll('#source-editor .cm-line')].find(line => line.textContent === `## 第 ${n} 节`);
checks.sourceAtSection60 = visible(sourceHeading(60));
window.moye.command('source');
await settle();
checks.richStillAtSection60 = visible(section(60));
window.moye.command('source');
await settle();
outlineButton(42).click();
await settle();
window.moye.command('source');
await settle();
checks.sourceNavigationToRich = visible(section(42));
const after = window.moye.debugState();
checks.navigationDidNotEdit = after.markdown === long && after.sourceUndoDepth === historyBefore.sourceUndoDepth && after.richUndoDepth === historyBefore.richUndoDepth;
return checks;
