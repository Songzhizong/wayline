# Wayline 猫咪标志

[WaylineCat.swift](../../Wayline/DesignSystem/WaylineCat.swift) 定义 1.27∶1 的对称猫头轮廓与镂空眼睛。修改轮廓后在工程根目录运行 `./Scripts/prepare-icon.sh`，由 [RenderIcon.swift](../../Scripts/RenderIcon.swift) 直接按各尺寸光栅化。

- 应用内用透明底蓝猫 `Wayline/Resources/WaylineBrand.png`，不套用系统图标底座。
- Dock 使用蓝底白猫。在 [1024 像素画布](Wayline.png)上，蓝色底板宽高均为 824 像素，四边各留 100 像素透明边距。Xcode 使用 AppIcon 资源目录，命令行用 iconutil 打包同一套十个尺寸。
- [菜单栏](../../docs/design/menubar.jpg) 采用单色模板，状态角标与剪影之间留 1.1 pt 透明间隔，运行异常为透明圆环和实心感叹号。菜单栏数据由当前会话提供。
