# dmgbuild 配置：生成「拖入应用程序」式安装镜像
# 通常直接用 ./make-dmg.sh（会读 Info.plist 的版本号并自动传 volume_name）；
# 手动调用形如：python3 -m dmgbuild -s dmg-settings.py -D volume_name="Wattch <版本>" Wattch-<版本>.dmg

appname = "Wattch"
app = "Wattch.app"

# 卷名不在这里写死：沿用命令行第一个参数（make-dmg.sh 传入 "Wattch <版本>"）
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
