/** First-run / signed-out screen: verify the endpoint + token, then hand over. */

import { useState, type FormEvent, type JSX } from "react";
import { resolveServerBase } from "../platform/base";
import { BrandMark } from "./BrandMark";
import type { Config } from "./config";
import { Icon } from "./icons";
import type { ResolvedTheme } from "./theme";

export interface ConnectScreenProps {
  config: Config;
  theme: ResolvedTheme;
  onToggleTheme: () => void;
  onConnect: (config: Config) => void;
}

export function ConnectScreen(props: ConnectScreenProps): JSX.Element {
  const [serverUrl, setServerUrl] = useState(props.config.serverUrl);
  const [token, setToken] = useState(props.config.token);
  const [reveal, setReveal] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    const next: Config = { serverUrl: serverUrl.trim().replace(/\/+$/, ""), token: token.trim() };
    if (!next.token) {
      setError("请填写访问令牌");
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const response = await fetch(`${resolveServerBase(next.serverUrl)}/api/v1/docs?limit=1`, {
        headers: { Authorization: `Bearer ${next.token}` },
      });
      if (response.status === 401 || response.status === 403) {
        throw new Error("访问令牌无效");
      }
      if (!response.ok) {
        throw new Error(`服务端返回 ${response.status}`);
      }
      props.onConnect(next);
    } catch (cause) {
      if (cause instanceof TypeError) setError("无法连接服务端，请检查地址是否可达");
      else setError(cause instanceof Error ? cause.message : "连接失败");
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="connect">
      <button
        className="icon-btn connect-theme"
        onClick={props.onToggleTheme}
        aria-label={props.theme === "dark" ? "切换到浅色" : "切换到深色"}
        title={props.theme === "dark" ? "切换到浅色" : "切换到深色"}
      >
        <Icon name={props.theme === "dark" ? "sun" : "moon"} />
      </button>
      <form className="connect-card" onSubmit={(event) => void submit(event)}>
        <div className="brand-lockup">
          <BrandMark size={44} animated />
          <div>
            <h1>Vessel PDF</h1>
            <p>本地优先的 PDF 手写与双链</p>
          </div>
        </div>
        <label className="field">
          <span>服务端地址</span>
          <input
            value={serverUrl}
            autoComplete="url"
            placeholder="http://127.0.0.1:7801（留空 = 同源）"
            onChange={(event) => setServerUrl(event.target.value)}
          />
        </label>
        <label className="field">
          <span>访问令牌</span>
          <div className="field-with-action">
            <input
              type={reveal ? "text" : "password"}
              value={token}
              autoComplete="current-password"
              placeholder="INKLAYER_TOKEN"
              onChange={(event) => setToken(event.target.value)}
            />
            <button
              type="button"
              className="icon-btn sm"
              aria-label={reveal ? "隐藏令牌" : "显示令牌"}
              onClick={() => setReveal((value) => !value)}
            >
              <Icon name={reveal ? "eye-off" : "eye"} size={16} />
            </button>
          </div>
        </label>
        <button className="btn primary lg" type="submit" disabled={busy || !token.trim()}>
          {busy ? <span className="spinner" /> : null}
          {busy ? "正在验证…" : "连接"}
        </button>
        {error ? (
          <p className="field-error" role="alert" key={error}>
            <Icon name="alert" size={15} />
            {error}
          </p>
        ) : null}
        <p className="connect-note">PDF 始终留在你的磁盘上；服务端只负责烘焙与多端同步。</p>
      </form>
    </div>
  );
}
