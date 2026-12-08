@echo off
if not exist "D:\Steam\steamapps\common\Dwarf Fortress\dfhack-config\glyph-toggle\original" (
    echo Backup folder not found:
    echo   D:\Steam\steamapps\common\Dwarf Fortress\dfhack-config\glyph-toggle\original
    pause
    exit /b 1
)
xcopy /Y "D:\Steam\steamapps\common\Dwarf Fortress\dfhack-config\glyph-toggle\original\*" "D:\Steam\steamapps\common\Dwarf Fortress\data\art\"
echo.
echo Restored the original font files.
echo Restart Dwarf Fortress to apply.
pause
