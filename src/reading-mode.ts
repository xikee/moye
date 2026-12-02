import { Compartment, EditorState } from '@codemirror/state';
import { EditorView } from '@codemirror/view';

export const sourceAccess = new Compartment();
export function sourceAccessRules(reading: boolean) {
  return [
    EditorState.readOnly.of(reading), EditorView.editable.of(!reading),
    EditorState.changeFilter.of(() => !reading),
    EditorView.contentAttributes.of({ tabindex: '0', 'aria-readonly': String(reading) }),
  ];
}

/** 正文链接和目录锚点使用同一手势，编辑时普通单击仍可放置光标。 */
export function shouldFollowDocumentLink(event: MouseEvent, reading: boolean) {
  return event.button === 0 && !event.altKey && !event.ctrlKey && !event.shiftKey && (reading || event.metaKey);
}

export function installReadingGestures(scroll: HTMLElement, isReading: () => boolean) {
  // 代码块等节点有自己的可编辑 DOM。阻止其默认写入，但不要阻止选区、copy 或查找输入框。
  for (const type of ['beforeinput', 'paste', 'cut', 'drop']) {
    scroll.addEventListener(type, event => {
      if (!isReading()) return;
      event.preventDefault();
      event.stopPropagation();
    }, true);
  }
  document.addEventListener('keydown', event => {
    if (!isReading() || event.isComposing || event.key !== ' ' || event.metaKey || event.ctrlKey || event.altKey) return;
    const target = event.target;
    if (target !== document.body && (!(target instanceof Element) || !scroll.contains(target) || target.closest('a,button,input,textarea,select'))) return;
    event.preventDefault();
    event.stopPropagation();
    scroll.scrollBy({ top: (event.shiftKey ? -1 : 1) * Math.max(1, scroll.clientHeight * 0.9), behavior: 'instant' });
  }, true);
}
