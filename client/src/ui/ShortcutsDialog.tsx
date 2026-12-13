/** Keyboard shortcut reference. */

import { useCallback, useEffect, type CSSProperties, type JSX } from "react";
import { Icon } from "./icons";
import { usePresence } from "./usePresence";

interface ShortcutGroup {
  title: string;
  items: readonly (readonly [keys: string, label: string])[];
}

const GROUPS: readonly ShortcutGroup[] = [
  {
    title: "工具",
    items: [
      ["P", "钢笔"],
      ["H", "荧光笔"],
      ["M", "马克笔"],
      ["E", "橡皮"],
      ["L", "套索"],
      ["T", "文本"],
      ["[ / ]", "减小 / 增大笔刷"],
    ],
  },
  {
    title: "编辑",
    items: [
      ["Ctrl / ⌘ + Z", "撤销"],
      ["Delete", "删除选区"],
      ["方向键", "微调选区（Shift 加速）"],
      ["Esc", "取消选区"],
    ],
  },
  {
    title: "视图",
    items: [
      ["滚轮 / 双指", "缩放"],
      ["右键 / 中键拖动", "平移画布"],
      ["+ / −", "放大 / 缩小"],
      ["0", "适应页面"],
      ["PgUp / PgDn", "上一页 / 下一页"],
    ],
  },
  {
    title: "应用",
    items: [
      ["Ctrl / ⌘ + B", "收起 / 展开文档库"],
      ["Ctrl / ⌘ + K", "搜索文档"],
      ["?", "打开快捷键"],
    ],
  },
];

export function ShortcutsDialog(props: { open: boolean; onClose: () => void }): JSX.Element | null {
  const presence = usePresence(props.open, 150);

  const requestClose = useCallback((): void => props.onClose(), [props.onClose]);

  useEffect(() => {
    if (!props.open) return;
    const onKeyDown = (event: KeyboardEvent): void => {
      if (event.key === "Escape") {
        event.preventDefault();
        requestClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [props.open, requestClose]);

  if (!presence.mounted) return null;

  return (
    <div
      className={presence.closing ? "modal-scrim closing" : "modal-scrim"}
      onClick={requestClose}
    >
      <div
        className="modal"
        role="dialog"
        aria-modal="true"
        aria-label="键盘快捷键"
        onClick={(event) => event.stopPropagation()}
      >
        <div className="modal-head">
          <h2>键盘快捷键</h2>
          <button className="icon-btn" aria-label="关闭" autoFocus onClick={requestClose}>
            <Icon name="close" size={16} />
          </button>
        </div>
        <div className="shortcut-grid">
          {GROUPS.map((group, index) => (
            <section
              key={group.title}
              style={{ "--group-index": index } as CSSProperties}
            >
              <h3>{group.title}</h3>
              <dl>
                {group.items.map(([keys, label]) => (
                  <div key={keys} className="shortcut-row">
                    <dt>
                      <kbd className="kbd">{keys}</kbd>
                    </dt>
                    <dd>{label}</dd>
                  </div>
                ))}
              </dl>
            </section>
          ))}
        </div>
      </div>
    </div>
  );
}
