# dmgbuild 配置：生成「拖入应用程序」式安装镜像
# 用法：python3 -m dmgbuild -s dmg-settings.py "Wattch 1.0" Wattch-1.0.dmg

appname = "Wattch"
app = "Wattch.app"

volume_name = "Wattch 1.0"
format = "UDZO"

files = [app]
symlinks = {"Applications": "/Applications"}

# 窗口与图标布局：左边 App，右边「应用程序」文件夹别名，中间留出拖拽距离
icon_locations = {
    "Wattch.app": (150, 190),
    "Applications": (470, 190),
}
window_rect = ((300, 200), (620, 400))
default_view = "icon-view"
icon_size = 128
text_size = 13

show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False

background = "builtin-arrow"
