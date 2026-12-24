# Wayline 猫咪标志

[WaylineCat.swift](../../Wayline/DesignSystem/WaylineCat.swift) 定义 1.27∶1 的对称猫头轮廓与镂空眼睛。修改轮廓后在工程根目录运行 `./Scripts/prepare-icon.sh`，由 [RenderIcon.swift](../../Scripts/RenderIcon.swift) 直接按各尺寸光栅化。

- 侧边栏和首次设置页使用透明底图标。正式版加载蓝猫 `Wayline/Resources/WaylineBrand.png`，开发版绘制与 Dock 同色的橙色安全帽猫。
- 正式版 Dock 使用蓝底白猫。在 [1024 像素画布](Wayline.png)上，蓝色底板宽高均为 824 像素，四边各留 100 像素透明边距。Xcode 使用 AppIcon 资源目录，命令行用 iconutil 打包同一套十个尺寸。
- [开发版](../../docs/design/development-icon.jpg)的 Dock（AppIconDev 橙底白猫）、菜单栏和设置预览共用[B 方案的双槽宽檐安全帽](../../docs/design/menubar-development.jpg)。
- [菜单栏](../../docs/design/menubar.jpg) 采用单色模板，状态角标与剪影之间留 1.1 pt 透明间隔，运行异常为透明圆环和实心感叹号。菜单栏数据由当前会话提供。
