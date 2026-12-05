import { rm } from 'node:fs/promises'
import type { Context } from 'cordis'
import { ui, type Feature, type FeatureRuntime } from '@auto-mas/plugin-sdk/server/features'
import { Schema } from '@auto-mas/plugin-sdk/server/schema'
import { VirtualDisplay } from './lib/virtual-display.ts'

const id = 'virtual-display'
const Config = Schema.object({
  beforeDesktopGame: Schema.boolean().default(false).description('运行关联 Windows 桌面游戏的托管时按需挂接虚拟显示器'),
})

export default function createFeature({ files }: FeatureRuntime): Feature {
  return { id, name: '虚拟显示器', description: '连接和释放由 Cordis 持有的 Parsec 虚拟显示器', component: {
    Config,
    async apply(ctx: Context, config: ReturnType<typeof Config>) {
      const directory = await files.forPlugin(id).work()
      const display = new VirtualDisplay(directory)
      ctx.effect(() => async () => {
        try { await display.close() }
        finally { await rm(directory, { recursive: true, force: true }) }
      })
      if (config.beforeDesktopGame && process.platform === 'win32' && process.arch === 'x64') ctx.on('mas/before-targets', async (script, options, cleanup) => {
        const game = script.game as { kind?: string } | undefined
        if (game?.kind !== 'desktop' && game?.kind !== 'starward') return
        options.signal.throwIfAborted()
        cleanup.push(await display.acquire())
        options.log('虚拟显示器已挂接')
      })
      ctx.inject(['mas.ui'], scope => {
        ui(scope).panel(scope, id, [
          { type: 'metrics', title: '虚拟显示器', query: 'virtual-display.status' },
          { type: 'form', title: '检查已安装的 Parsec 驱动', action: 'virtual-display.probe', result: true, fields: [] },
          { type: 'form', title: '挂接虚拟显示器', action: 'virtual-display.mount', fields: [] },
          { type: 'form', title: '释放手动挂接的显示器', action: 'virtual-display.unmount', fields: [] },
        ], {
          'virtual-display.status': () => [{ label: '状态', value: process.platform !== 'win32' || process.arch !== 'x64' ? '主机不支持'
            : display.mounted ? '正在使用' : '空闲' }],
        }, {
          'virtual-display.probe': async () => ({ version: await display.probe() }),
          'virtual-display.mount': () => display.mount(),
          'virtual-display.unmount': () => display.unmount(),
        })
      })
    },
  } }
}
