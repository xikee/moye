// 运行在隔离的 WKWebView，调用方已载入报告样例的副本。
const $ = id => document.getElementById(id);
const checks = {};
const top = document.querySelector('.ProseMirror');
top.focus();
const selection = getSelection();
selection.collapse(top.querySelector('h1'), 0);
window.moye.command('find');
$('find-input').value = '青竹';
$('find-input').dispatchEvent(new Event('input'));
checks.initialSearchCount = $('find-result').textContent === '3 处';
$('find-prev').click();
checks.reverseSearchFromStart = $('find-result').textContent === '3 / 3';
$('find-next').click();
checks.forwardSearchWrap = $('find-result').textContent === '1 / 3';
const lastParagraph = [...top.querySelectorAll('p')].find(p => p.textContent === '只改这里。');
const end = document.createRange();
end.selectNodeContents(lastParagraph);
end.collapse(false);
top.focus();
selection.removeAllRanges();
selection.addRange(end);
document.execCommand('insertText', false, '青竹');
const deadline = Date.now() + 2000;
while (top.querySelectorAll('.search-match').length !== 4 && Date.now() < deadline) {
  await new Promise(resolve => setTimeout(resolve, 20));
}
checks.searchCountFollowsEdit = $('find-result').textContent === '1 / 4' && top.querySelectorAll('.search-match').length === 4;
$('find-close').click();
const beforeZoom = Number.parseFloat(getComputedStyle($('outline').querySelector('button')).fontSize);
window.moye.command('zoomIn');
const afterZoom = Number.parseFloat(getComputedStyle($('outline').querySelector('button')).fontSize);
checks.navigationTextZoom = afterZoom > beforeZoom && Number.parseFloat(getComputedStyle($('save-status')).fontSize) > 9;
window.moye.command('zoomReset');
$('more-button').click();
const expanded = $('more-button').getAttribute('aria-expanded') === 'true';
document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
checks.menuCollapseState = expanded && $('more-button').getAttribute('aria-expanded') === 'false' && $('more-menu').hidden;
return checks;
