# speakeasy SE 图标

哑光黑圆角底搭配纯白无衬线 SE 字形与彩虹声波丝带（应用图标），以及纯排版 SE 独立矢量字形（菜单栏图标）。

- 应用图标矢量源：`Assets/AppIcon.svg`，1024 × 1024，圆角底外透明；高质量渲染输出：`Assets/AppIcon.png`。
- 菜单栏矢量源：`Sources/VoiceInput/Resources/MenuBarIcon.svg`，纯排版 SE 矢量路径，`100 × 100` 居中透明底，运行时以 Template Image 自动适配 macOS 浅色/深色模式。
- 使用 `swift Scripts/render-icon.swift` 重新生成矢量源、1024 × 1024 PNG 应用图标与菜单栏预览，再运行 `Scripts/build-app.sh` 生成各尺寸 ICNS 并打包到 `build/speakeasy.app`。
