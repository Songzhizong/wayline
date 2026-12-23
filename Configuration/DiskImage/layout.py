"""Write Finder metadata on the mounted image without automating Finder."""
import sys
from pathlib import Path
from ds_store import DSStore
from mac_alias import Alias

volume = Path(sys.argv[1])
picture = Alias.for_file(str(volume / ".background" / "install.tiff"))
picture.volume.posix_path = b"/Volumes/" + str(sys.argv[2]).encode()
with DSStore.open(str(volume / ".DS_Store"), "w+") as store:
    store["."]["vSrn"] = ("long", 1)
    store["."]["vstl"] = ("type", b"icnv")
    store["."]["bwsp"] = dict(WindowBounds="{{240, 180}, {600, 440}}",
        ShowToolbar=False, ShowStatusBar=False, ShowSidebar=False,
        ShowPathbar=False, ShowTabView=False, ContainerShowSidebar=False)
    store["."]["icvp"] = dict(viewOptionsVersion=1, iconSize=96.0, textSize=14.0,
        arrangeBy="none", gridSpacing=100.0, gridOffsetX=0.0, gridOffsetY=0.0,
        labelOnBottom=True, showIconPreview=True, showItemInfo=False,
        backgroundType=2, backgroundImageAlias=picture.to_bytes())
    store["Wayline.app"]["Iloc"] = (146, 140)
    store["Applications"]["Iloc"] = (454, 140)
    store["安装说明.txt"]["Iloc"] = (300, 333)
