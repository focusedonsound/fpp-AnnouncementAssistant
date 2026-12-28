<?php
// /home/fpp/media/plugins/fpp-AnnouncementAssistant/www/trigger.php

header('Content-Type: application/json; charset=utf-8');

$configFile = "/home/fpp/media/config/announcementassistant.json";
$musicRoot  = "/home/fpp/media/music";
$script     = "/home/fpp/media/plugins/fpp-AnnouncementAssistant/scripts/aa_play.sh";
$logFile    = "/home/fpp/media/logs/plugin-fpp-AnnouncementAssistant.log";

function logLine($logFile, $msg) {
    $ts = date('Y-m-d H:i:s');
    @file_put_contents($logFile, "[$ts] [trigger] $msg\n", FILE_APPEND | LOCK_EX);
}

function jsonOut($status, $message, $extra = []) {
    $payload = array_merge(["status" => $status, "message" => $message], $extra);
    echo json_encode($payload);
    exit;
}

// Launch aa_play.sh fully DETACHED from this web request.
//
// The player runs for the length of the clip (tens of seconds). Under
// php-fpm (systemd service, default KillMode=control-group) every process
// in the request's cgroup is killed the instant the HTTP response returns -
// which reaps a plain `... &` background child BEFORE it reaches the
// "Play Media" API call, so the announcement never actually plays even
// though the UI shows "Triggered" (the request returned OK). setsid puts
// the player in its own session/process group so it outlives the request;
// nohup is the fallback where setsid is unavailable. stdin from /dev/null
// so nothing ties it back to the web server. This mirrors the detachment
// the FPP-Command entry point (commands/aa_cmd_play.sh) already does.
function dispatchDetached($script, $argStr, $logFile) {
    $run = "bash " . escapeshellarg($script)
         . ($argStr !== "" ? " " . $argStr : "")
         . " </dev/null >> " . escapeshellarg($logFile) . " 2>&1";
    $inner = "if command -v setsid >/dev/null 2>&1; then setsid $run & "
           . "else nohup $run & fi; echo \$!";
    $cmd = "bash -lc " . escapeshellarg($inner);
    $out = [];
    $rc  = 0;
    exec($cmd, $out, $rc);
    return [trim($out[0] ?? ""), $rc, $cmd];
}

function isAudioFile($path) {
    return (bool)preg_match('/\.(wav|mp3|ogg|flac|m4a)$/i', $path);
}

function normalizeMusicPath($musicRoot, $value) {
    $value = trim((string)$value);
    if ($value === "") return "";

    // Accept either absolute path or "music/..."
    if (strpos($value, "music/") === 0) {
        $value = "/home/fpp/media/" . $value;
    }

    // Must be under /home/fpp/media/music
    if (strpos($value, $musicRoot . "/") !== 0) return "";
    if (!isAudioFile($value)) return "";
    if (!file_exists($value)) return "";

    return $value;
}

function getDuckForButton($cfg, $slot) {
    // Priority:
    // 1) button-specific duck keys
    // 2) global cfg duck
    // 3) fallback 25%
    $btn = $cfg["buttons"][$slot] ?? [];

    $candidates = [
        $btn["duck"]        ?? null,
        $btn["duckPct"]     ?? null,
        $btn["duckPercent"] ?? null,
        $btn["duck_percent"]?? null,
        $cfg["duck"]        ?? null,
    ];

    foreach ($candidates as $v) {
        if ($v === null) continue;
        $v = trim((string)$v);
        if ($v === "") continue;

        // Normalize to "NN%"
        if (preg_match('/^\d+$/', $v)) return $v . "%";
        if (preg_match('/^\d+%$/', $v)) return $v;
    }
    return "25%";
}

// ---- Request parsing ----
$action = strtolower(trim((string)($_REQUEST["action"] ?? "play"))); // play|stop
$slot   = isset($_REQUEST["slot"]) ? intval($_REQUEST["slot"]) : -1;
$debug  = isset($_REQUEST["debug"]) ? intval($_REQUEST["debug"]) : 0;

logLine($logFile, "REQUEST action=$action slot=$slot debug=$debug remote=" . ($_SERVER["REMOTE_ADDR"] ?? "unknown"));

// Validate script exists
if (!file_exists($script)) {
    logLine($logFile, "ERROR missing script: $script");
    jsonOut("ERROR", "Missing script: $script");
}

// RESET COUNTS: zero out the play counts file
if ($action === "reset_counts") {
    // Persistent store under plugindata/ (survives plugin update/reinstall).
    $countDir  = "/home/fpp/media/plugindata/fpp-AnnouncementAssistant";
    $countFile = "$countDir/aa_play_counts.json";
    $legacyFile = "/home/fpp/media/plugins/fpp-AnnouncementAssistant/state/aa_play_counts.json";
    @mkdir($countDir, 0775, true);
    if (@file_put_contents($countFile, "{}") === false) {
        logLine($logFile, "ERROR: could not reset play counts file");
        jsonOut("ERROR", "Could not reset play counts.");
    }
    // Drop the legacy in-checkout file so it can't resurface as a fallback.
    if (file_exists($legacyFile)) { @unlink($legacyFile); }
    logLine($logFile, "Play counts reset.");
    jsonOut("OK", "Play counts reset.");
}

// STOP: stop any currently playing announcement(s)
if ($action === "stop") {
    // Optional slot passed from UI; not required for stop-all.
    list($pid, $rc, $cmd) = dispatchDetached($script, "--stop", $logFile);

    logLine($logFile, "STOP dispatched rc=$rc pid=" . ($pid ?: "n/a") . " cmd=" . $cmd);

    if ($rc !== 0) {
        jsonOut("ERROR", "Failed to dispatch stop.", ["rc" => $rc]);
    }
    jsonOut("OK", "Stop requested.", ["pid" => $pid]);
}

// PLAY: slot is required
if ($slot < 0 || $slot > 5) {
    logLine($logFile, "ERROR invalid slot: $slot");
    jsonOut("ERROR", "Invalid slot");
}

if (!file_exists($configFile)) {
    logLine($logFile, "ERROR config not found: $configFile");
    jsonOut("ERROR", "Config not found. Save settings first.");
}

$cfgRaw = @file_get_contents($configFile);
$cfg = json_decode($cfgRaw ?: "", true);

if (!is_array($cfg)) {
    logLine($logFile, "ERROR invalid config JSON. First 120 chars=" . substr((string)$cfgRaw, 0, 120));
    jsonOut("ERROR", "Invalid config JSON.");
}

$btn = $cfg["buttons"][$slot] ?? null;
if (!$btn || empty($btn["file"])) {
    logLine($logFile, "ERROR no file assigned for slot=$slot");
    jsonOut("ERROR", "No audio file assigned to this button.");
}

$file = normalizeMusicPath($musicRoot, $btn["file"]);
if ($file === "") {
    logLine($logFile, "ERROR file invalid/missing for slot=$slot raw=" . ($btn["file"] ?? ""));
    jsonOut("ERROR", "Selected file is missing or not under /home/fpp/media/music.");
}

$duck  = getDuckForButton($cfg, $slot);
$label = isset($btn["label"]) && trim((string)$btn["label"]) !== "" ? $btn["label"] : ("Announcement " . ($slot + 1));

logLine($logFile, "PLAY slot=$slot label=" . json_encode($label) . " file=" . json_encode($file) . " duck=" . json_encode($duck));

// Run detached + capture PID
$argStr = escapeshellarg($file) . " " . escapeshellarg($duck) . " " . escapeshellarg((string)$slot);
list($pid, $rc, $cmd) = dispatchDetached($script, $argStr, $logFile);

logLine($logFile, "PLAY dispatched rc=$rc pid=" . ($pid ?: "n/a") . " cmd=" . $cmd);

if ($rc !== 0) {
    jsonOut("ERROR", "Failed to dispatch announcement.", ["rc" => $rc]);
}

jsonOut("OK", "Triggered: " . $label, [
    "slot" => $slot,
    "duck" => $duck,
    "pid"  => $pid,
    "file" => $file,
]);
