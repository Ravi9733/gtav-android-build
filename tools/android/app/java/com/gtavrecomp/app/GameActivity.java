package com.gtavrecomp.app;

import android.os.Bundle;
import android.app.AlertDialog;
import android.util.Log;
import android.view.WindowManager;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.util.ArrayList;

import org.libsdl.app.SDLActivity;

/**
 * SDL activity that runs the recompiled game (libmain.so, SDL_main). Game data lives in the app's
 * external files directory (adb-writable without storage permissions):
 *   files/game/disc2_files, files/game/update, files/userdata; the log goes to files/logs/gtav.log.
 * files/args.txt adds runtime flags, one per line (lines starting with # are ignored); a line
 * env:NAME=VALUE sets an environment variable for the game instead.
 */
public class GameActivity extends SDLActivity {
    private static final String TAG = "GtavRecomp";

    /**
     * Catch an incomplete release install before SDL loads libmain.so and starts the native
     * renderer. The public APK relies on the on-device build kit and shader tools being present;
     * a missing component otherwise looks like a silent black screen.
     */
    private String releaseRuntimeProblem() {
        if (!isReleaseLayout(this)) return null;
        String[] required = {
            "libmain.so", "libgtav_fast.so", "libgtav_setup.so",
            "librexruntime.so", "librexgpu-xenos.so", "libc++_shared.so",
            "libclang_exe.so", "liblld_exe.so", "libdxc_exe.so",
            "libdxcompiler.so", "libxenosrecomp_exe.so", "librexglue_exe.so"
        };
        File nativeDir = new File(getApplicationInfo().nativeLibraryDir);
        for (String name : required) {
            File file = new File(nativeDir, name);
            if (!file.isFile() || file.length() == 0) {
                return "The installed APK is incomplete. Missing native component:\n"
                    + file.getAbsolutePath()
                    + "\n\nReinstall the complete v0.6.0 APK.";
            }
        }
        // Android executes these tools directly from nativeLibraryDir. A copied ELF that lost
        // its executable bit is present but still cannot launch, which otherwise looks like a
        // shader-translation black screen later in startup.
        String[] executableTools = {
            "libclang_exe.so", "liblld_exe.so", "libdxc_exe.so",
            "libxenosrecomp_exe.so", "librexglue_exe.so"
        };
        for (String name : executableTools) {
            File tool = new File(nativeDir, name);
            if (!tool.canExecute()) {
                return "The installed APK cannot execute a required build tool:\n"
                    + tool.getAbsolutePath()
                    + "\n\nReinstall the complete v0.6.0 APK.";
            }
        }
        File external = getExternalFilesDir(null);
        if (external == null) return "Android did not provide the app's files directory.";
        File shaderHeader = new File(external, "tools/shader_common.h");
        if (!shaderHeader.isFile() || shaderHeader.length() == 0) {
            return "The shader support files are not installed. Open the setup screen and press "
                + "Install again so the APK can unpack its build tools.";
        }
        File game = new File(getFilesDir(), "libgtav_game.so");
        if (!game.isFile() || game.length() == 0) {
            return "The game library has not been built on this device. Return to setup and press Install.";
        }
        return null;
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        String problem = releaseRuntimeProblem();
        if (problem != null) {
            super.onCreate(savedInstanceState);
            new AlertDialog.Builder(this)
                .setTitle("GTA V cannot start")
                .setMessage(problem)
                .setPositiveButton("OK", (dialog, which) -> finish())
                .setOnCancelListener(dialog -> finish())
                .show();
            Log.e(TAG, problem);
            return;
        }
        // SDL picks the orientation from the window it creates (the runtime's is resizable, so
        // portrait was allowed): the game is landscape only.
        try {
            android.system.Os.setenv("SDL_ORIENTATIONS", "LandscapeLeft LandscapeRight", true);
            // No accelerometer-as-joystick and no HIDAPI: both keep SDL's event loop polling (a
            // whole big core spent in joystick detection); pads come through Android's input events.
            android.system.Os.setenv("SDL_ACCELEROMETER_AS_JOYSTICK", "0", true);
            android.system.Os.setenv("SDL_JOYSTICK_HIDAPI", "0", true);
        } catch (Exception e) {
            Log.w(TAG, "setenv: " + e);
        }
        // args.txt env: lines before super.onCreate loads libmain.so: its static initializers read
        // some variables (GTAV_NATIVE_FETCH_RESOLVE), and getArguments runs only after the load.
        File extra = new File(getExternalFilesDir(null), "args.txt");
        if (extra.exists()) {
            try (BufferedReader reader = new BufferedReader(new FileReader(extra))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    line = line.trim();
                    if (line.startsWith("env:") && line.indexOf('=') > 4) {
                        int eq = line.indexOf('=');
                        android.system.Os.setenv(line.substring(4, eq), line.substring(eq + 1), true);
                    }
                }
            } catch (Exception e) {
                Log.w(TAG, "args.txt env: " + e);
            }
        }
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    }

    @Override
    protected String[] getLibraries() {
        // SDL3 is linked statically into librexruntime.so; loading libmain.so pulls in its deps.
        return new String[] { "main" };
    }

    /**
     * The public APK: no game code (libmain.so is a shim; libgtav_fast.so holds ours and the
     * player's libgtav_game.so comes from their PC's Build for Android, see SetupActivity).
     */
    static boolean isReleaseLayout(android.content.Context c) {
        // libgtav_fast.so is the normal release marker. Also recognize the release build kit:
        // if that one library is accidentally absent, preflight must still run and report it
        // instead of falling through to SDL's native loader and crashing at a black screen.
        if (new File(c.getApplicationInfo().nativeLibraryDir, "libgtav_fast.so").exists()) {
            return true;
        }
        try (java.io.InputStream ignored = c.getAssets().open("kit.zip")) {
            return true;
        } catch (Exception ignored) {
            return false;
        }
    }

    /** The release defaults (tools/android/args.txt): files/args.txt lines come after and win. */
    private static final String[] RELEASE_ARGS = {
        // The release build must render into SDL's Android Vulkan surface. These were
        // accidentally copied from a headless profiling configuration and disabled every
        // visible frame while leaving audio/game threads running (the reported black screen).
        "--headless=false", "--log_level=info", "--gtav_native=on", "--gtav_fps_limit=0",
        "--gpu_skip_rendering=false", "--gpu_skip_rendering_lag_ms=6", "--vsync=false",
        "--gtav_native_vsync=true", "--vulkan_log_debug_messages=false", "--window_presenter=true",
        "--gtav_native_texture_budget_mb=384",
    };

    /**
     * --gtav_widescreen with the screen's own aspect ratio (landscape: long side over short side).
     * The native side clamps it to 4:3..2.4; the phone's screen is read here because the game
     * applies it before SDL has made its window.
     */
    private java.util.List<String> widescreenArgs() {
        android.graphics.Rect screen = getWindowManager().getMaximumWindowMetrics().getBounds();
        float longSide = Math.max(screen.width(), screen.height());
        float shortSide = Math.min(screen.width(), screen.height());
        if (shortSide <= 0) return java.util.Collections.emptyList();
        return java.util.Arrays.asList("--gtav_widescreen=true",
            String.format(java.util.Locale.US, "--gtav_widescreen_aspect=%.4f", longSide / shortSide));
    }

    @Override
    protected String[] getArguments() {
        File files = getExternalFilesDir(null);
        String root = files.getAbsolutePath();
        new File(files, "logs").mkdirs();
        ArrayList<String> args = new ArrayList<>();
        if (new File(files, "data/data_installed.txt").exists()) {
            // Installed by the setup screen (install.cpp RunDataInstall layout).
            new File(files, "data/user").mkdirs();
            args.add("--game_data_root=" + root + "/data/game");
            args.add("--update_data_root=" + root + "/data/update");
            args.add("--user_data_root=" + root + "/data/user");
        } else {
            // Developer layout (pushed with adb).
            new File(files, "userdata").mkdirs();
            args.add("--game_data_root=" + root + "/game/disc2_files");
            args.add("--update_data_root=" + root + "/game/update");
            args.add("--user_data_root=" + root + "/userdata");
        }
        if (isReleaseLayout(this)) {
            for (String a : RELEASE_ARGS) args.add(a);
        }
        args.add("--gpu_plugin=xenos");
        // Widescreen: the game's 16:9 follows the screen (a 19.5:9 phone gets the wider view, no bars).
        // Before args.txt, so a line there (--gtav_widescreen=false) wins.
        args.addAll(widescreenArgs());
        args.add("--log_file=" + root + "/logs/gtav.log");
        args.add("--log_max_file_size_mb=256");
        args.add("--log_max_files=2");
        File extra = new File(files, "args.txt");
        if (extra.exists()) {
            try (BufferedReader reader = new BufferedReader(new FileReader(extra))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    line = line.trim();
                    if (!line.isEmpty() && !line.startsWith("#") && !line.startsWith("env:")) {
                        args.add(line);
                    }
                }
            } catch (Exception e) {
                Log.w(TAG, "args.txt: " + e);
            }
        }
        // One value per flag, the last one winning (files/args.txt over the defaults): the
        // command-line parser (CLI11) rejects a repeated option and then applies none of them.
        java.util.LinkedHashMap<String, String> byName = new java.util.LinkedHashMap<>();
        for (String a : args) {
            int eq = a.indexOf('=');
            String name = eq < 0 ? a : a.substring(0, eq);
            if (name.startsWith("--no-")) name = "--" + name.substring(5);
            byName.remove(name);
            byName.put(name, a);
        }
        args = new ArrayList<>(byName.values());
        Log.i(TAG, "arguments: " + String.join(" ", args));
        return args.toArray(new String[0]);
    }
}
