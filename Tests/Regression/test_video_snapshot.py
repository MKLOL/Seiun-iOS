"""Exercise the Objective-C exception boundary without racing a real decoder."""
from pathlib import Path
import subprocess
import tempfile
import unittest


class VideoSnapshotTests(unittest.TestCase):
    def test_output_disappearing_during_capture_is_recoverable(self):
        source = Path(__file__).resolve().parents[2] / "Libraries/VideoSnapshot/Sources/VideoSnapshot"
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            # Only the player is a stand-in. Compile the app's actual exception handler.
            (work / "VLCKit").mkdir()
            (work / "VLCKit/VLCMediaPlayer.h").write_text("""
                @interface VLCMediaPlayer : NSObject
                - (void)saveVideoSnapshotAt:(NSString *)path withWidth:(int)w andHeight:(int)h;
                @end
            """)
            (work / "probe.m").write_text("""
                #import "VideoSnapshot.h"
                @implementation VLCMediaPlayer
                - (void)saveVideoSnapshotAt:(NSString *)path withWidth:(int)w andHeight:(int)h {
                    if ([path isEqualToString:@"ok"] && w == 480 && h == 0) return;
                    [NSException raise:path format:@"No video output"];
                }
                @end
                int main(void) {
                    @autoreleasepool {
                        VLCMediaPlayer *player = [VLCMediaPlayer new];
                        if (SeiunRequestVideoSnapshot(player, @"Can't take a video snapshot", 480, 0)) return 1;
                        if (!SeiunRequestVideoSnapshot(player, @"ok", 480, 0)) return 2;
                        @try {
                            SeiunRequestVideoSnapshot(player, @"Unrelated", 480, 0);
                            return 3;
                        } @catch (NSException *exception) {
                            return [exception.name isEqualToString:@"Unrelated"] ? 0 : 4;
                        }
                    }
                }
            """)
            subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-framework", "Foundation",
                            "-I", str(source / "include"), "-I", str(work), str(source / "VideoSnapshot.m"),
                            "probe.m", "-o", "probe"], cwd=work, check=True, timeout=60)
            subprocess.run([str(work / "probe")], cwd=work, check=True, timeout=10)
