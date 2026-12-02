// Package entry imported by the DSH plugin loader (package.json "main").
// Keep the runtime dependency behind a dynamic import: if the installed
// package directory is incomplete, the plugin degrades to inert instead of
// aborting the whole plugin tree at boot.
let plugin
try {
  plugin = await import('./plugin.js')
} catch (error) {
  const detail = error instanceof Error ? error.message : String(error)
  console.error(
    '[dsh-status-hud] 插件依赖加载失败，本次启动已自动停用（不影响 DSH 其他功能）。\n'
    + `[dsh-status-hud] 原因: ${detail}\n`
    + '[dsh-status-hud] 修复: 在 profile 中重新执行 `pnpm add` 安装本插件后重启。',
  )
  plugin = { name: 'dsh-status-hud', inject: [], Config: undefined, apply() {} }
}

export const name = plugin.name
export const inject = plugin.inject
export const Config = plugin.Config

export function apply(ctx, config = {}) {
  return plugin.apply(ctx, config)
}
