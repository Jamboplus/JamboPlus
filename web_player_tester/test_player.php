<?php
declare(strict_types=1);

$self = basename($_SERVER['SCRIPT_NAME'] ?? 'test_player.php');
$targetUrl = isset($_GET['target']) ? trim((string)$_GET['target']) : (isset($_POST['target']) ? trim((string)$_POST['target']) : '');
$packageName = isset($_GET['pkg']) && !empty($_GET['pkg']) ? trim((string)$_GET['pkg']) : (isset($_POST['pkg']) && !empty($_POST['pkg']) ? trim((string)$_POST['pkg']) : 'com.jamboplus');

function proxyRequest(string $url, string $package, ?string $postData = null, bool $isBinary = false): array {
    $parsed = parse_url($url);
    $referer = ($parsed['scheme'] ?? 'https') . '://' . ($parsed['host'] ?? '');

    $headers = [
        'User-Agent: Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
        'X-Requested-With: ' . $package,
        'Referer: ' . $referer . '/',
        'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
    ];

    $ch = curl_init();
    curl_setopt($ch, CURLOPT_URL, $url);
    curl_setopt($ch, CURLOPT_RETURNTRANSFER, true);
    curl_setopt($ch, CURLOPT_HTTPHEADER, $headers);
    curl_setopt($ch, CURLOPT_FOLLOWLOCATION, true);
    curl_setopt($ch, CURLOPT_SSL_VERIFYPEER, false);
    curl_setopt($ch, CURLOPT_SSL_VERIFYHOST, false);
    curl_setopt($ch, CURLOPT_TIMEOUT, 15);

    if ($postData !== null) {
        curl_setopt($ch, CURLOPT_POST, true);
        curl_setopt($ch, CURLOPT_POSTFIELDS, $postData);
        if ($isBinary) {
            $headers[] = 'Content-Type: application/octet-stream';
            curl_setopt($ch, CURLOPT_HTTPHEADER, $headers);
        }
    }

    $response = curl_exec($ch);
    $httpCode = (int)curl_getinfo($ch, CURLINFO_HTTP_CODE);
    $contentType = (string)curl_getinfo($ch, CURLINFO_CONTENT_TYPE);
    $effectiveUrl = (string)curl_getinfo($ch, CURLINFO_EFFECTIVE_URL);
    curl_close($ch);

    return [
        'code' => $httpCode,
        'type' => $contentType,
        'effective_url' => $effectiveUrl,
        'body' => (string)$response
    ];
}

// License Proxy Handler
if (isset($_GET['license_proxy'])) {
    $licenseUrl = (string)($_GET['url'] ?? '');
    $rawInput = file_get_contents('php://input');
    $upstreamBase = rtrim((string)($_GET['base'] ?? ''), '/');
    $finalProxyUrl = ($upstreamBase ? $upstreamBase . '/license_proxy.php?url=' : '') . urlencode($licenseUrl);

    if (empty($finalProxyUrl)) {
        http_response_code(400);
        exit;
    }

    $res = proxyRequest($finalProxyUrl, $packageName, $rawInput, true);
    http_response_code($res['code']);
    if ($res['type']) header('Content-Type: ' . $res['type']);
    header('Access-Control-Allow-Origin: *');
    header('Access-Control-Allow-Methods: POST, GET, OPTIONS');
    header('Access-Control-Allow-Headers: *');
    echo $res['body'];
    exit;
}

// Stream Proxy Handler
if (isset($_GET['stream_proxy'])) {
    if (empty($targetUrl)) {
        http_response_code(400);
        exit('Invalid stream URL');
    }

    $parsed = parse_url($targetUrl);
    $baseOrigin = ($parsed['scheme'] ?? 'https') . '://' . ($parsed['host'] ?? '');
    $baseHost = $baseOrigin . rtrim(dirname($parsed['path'] ?? '/'), '/');

    // Token refresh / API forwarder
    if (isset($_GET['ajax']) || isset($_GET['refresh']) || isset($_GET['api'])) {
        $sep = (strpos($targetUrl, '?') !== false) ? '&' : '?';
        $res = proxyRequest($targetUrl . $sep . 'ajax=1&refresh=1&_t=' . (string)($_GET['_t'] ?? round(microtime(true) * 1000)), $packageName);
        header('Content-Type: application/json; charset=utf-8');
        header('Access-Control-Allow-Origin: *');
        http_response_code($res['code']);
        echo $res['body'];
        exit;
    }

    $res = proxyRequest($targetUrl, $packageName);
    if ($res['code'] !== 200 || empty($res['body'])) {
        http_response_code($res['code'] ?: 500);
        echo "<div style='background:#111;color:#fff;padding:20px;font-family:sans-serif;'>Playback unavailable (HTTP {$res['code']})</div>";
        exit;
    }

    $html = $res['body'];
    $isDirectStream = preg_match('/\.(m3u8|mpd)(\?.*)?$/i', $res['effective_url']) ||
                      str_contains($res['type'], 'application/dash+xml') ||
                      str_starts_with(trim($html), '<?xml') ||
                      str_starts_with(trim($html), '<MPD');

    if ($isDirectStream) {
        $streamUrl = $res['effective_url'] ?: $targetUrl;
        ?>
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <script src="https://ajax.googleapis.com/ajax/libs/shaka-player/4.3.5/shaka-player.compiled.js"></script>
            <style>body,html{margin:0;padding:0;width:100%;height:100%;background:#000;overflow:hidden;}video{width:100%;height:100%;}</style>
        </head>
        <body>
            <video id="video" autoplay controls playsinline></video>
            <script>
                document.addEventListener('DOMContentLoaded', async () => {
                    shaka.polyfill.installAll();
                    const video = document.getElementById('video');
                    const player = new shaka.Player(video);
                    try {
                        await player.load(<?= json_encode($streamUrl) ?>);
                    } catch (e) {
                        console.error('Playback error:', e);
                    }
                });
            </script>
        </body>
        </html>
        <?php
        exit;
    }

    $localOrigin = ((!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') ? 'https' : 'http') . '://' . ($_SERVER['HTTP_HOST'] ?? '127.0.0.1:8080');

    // Rewrite relative DRM calls with absolute local origin
    $html = str_replace(
        "'license_proxy.php?url='",
        "'" . $localOrigin . '/' . $self . "?license_proxy=1&pkg=" . urlencode($packageName) . "&base=" . urlencode($baseHost) . "&url='",
        $html
    );

    // Rewrite root-relative API and check endpoints so they resolve to upstream server
    $html = preg_replace('/window\.__API_URL__\s*=\s*["\'](\/[^"\']+)["\']/', 'window.__API_URL__ = "' . $baseOrigin . '$1"', $html);
    $html = preg_replace('/window\.__CHECK_URL__\s*=\s*["\'](\/[^"\']+)["\']/', 'window.__CHECK_URL__ = "' . $baseOrigin . '$1"', $html);

    // Remove anti-devtools killswitch script so it doesn't wipe iframe playback
    $html = preg_replace('/<!--\s*K2 ANTI-INSPECT.*?<\/script>/s', '<!-- shield bypassed -->', $html);

    // Route API & token refresh through local proxy with absolute local origin
    $apiProxy = $localOrigin . '/' . $self . '?stream_proxy=1&pkg=' . urlencode($packageName) . '&target=' . urlencode($targetUrl) . '&api=1';
    $html = preg_replace('/window\.__API_URL__\s*=\s*["\'][^"\']+["\']/', 'window.__API_URL__ = ' . json_encode($apiProxy), $html);

    // Inject base href so relative assets & endpoints resolve to the source origin
    if (!str_contains($html, '<base href=')) {
        $html = preg_replace('/<head[^>]*>/i', '$0' . "\n<base href=\"" . htmlspecialchars($baseOrigin) . "/\">", $html, 1);
    }

    header('Access-Control-Allow-Origin: *');
    header('Access-Control-Allow-Methods: GET, POST, OPTIONS');
    header('Access-Control-Allow-Headers: *');
    header('Content-Type: text/html; charset=utf-8');
    echo $html;
    exit;
}
?>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Stream Player</title>
    <script src="https://cdn.tailwindcss.com"></script>
    <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/bootstrap-icons@1.11.0/font/bootstrap-icons.css">
    <style>body { background-color: #0b0f19; font-family: ui-sans-serif, system-ui, sans-serif; }</style>
</head>
<body class="text-white min-h-screen p-4 md:p-6 flex flex-col items-center">

    <div class="w-full max-w-5xl space-y-4">
        <form method="GET" action="<?= htmlspecialchars($self) ?>" class="bg-gray-900 border border-gray-800 p-4 rounded-xl shadow-xl space-y-4">
            <div class="grid grid-cols-1 md:grid-cols-12 gap-3">
                <div class="md:col-span-8">
                    <label class="block text-xs font-semibold text-gray-400 uppercase tracking-wider mb-1">
                        Stream URL
                    </label>
                    <input 
                        type="url" 
                        name="target" 
                        required 
                        placeholder="https://..." 
                        value="<?= htmlspecialchars($targetUrl) ?>"
                        class="w-full bg-gray-800 border border-gray-700 rounded-lg px-3 py-2 text-sm text-white focus:outline-none focus:border-indigo-500 font-mono"
                    >
                </div>

                <div class="md:col-span-4">
                    <label class="block text-xs font-semibold text-gray-400 uppercase tracking-wider mb-1">
                        Package Name
                    </label>
                    <input 
                        type="text" 
                        name="pkg" 
                        required 
                        value="<?= htmlspecialchars($packageName) ?>"
                        class="w-full bg-gray-800 border border-gray-700 rounded-lg px-3 py-2 text-sm text-white focus:outline-none focus:border-indigo-500 font-mono"
                    >
                </div>
            </div>

            <div class="flex items-center justify-end">
                <button 
                    type="submit" 
                    class="bg-indigo-600 hover:bg-indigo-500 text-white font-semibold px-5 py-2 rounded-lg text-sm flex items-center gap-2"
                >
                    <i class="bi bi-play-fill text-lg"></i> Play
                </button>
            </div>
        </form>

        <div class="bg-black border border-gray-800 rounded-xl overflow-hidden shadow-2xl relative" style="height: 540px; max-height: 75vh;">
            <?php if (!empty($targetUrl)): ?>
                <?php 
                    $iframeSrc = $self . '?stream_proxy=1&target=' . urlencode($targetUrl) . '&pkg=' . urlencode($packageName);
                ?>
                <iframe 
                    src="<?= htmlspecialchars($iframeSrc) ?>" 
                    class="w-full h-full border-0" 
                    allow="autoplay; fullscreen; encrypted-media; picture-in-picture" 
                    allowfullscreen>
                </iframe>
            <?php else: ?>
                <div class="w-full h-full flex items-center justify-center text-gray-600 text-sm">
                    Enter a stream URL above and click Play.
                </div>
            <?php endif; ?>
        </div>
    </div>

</body>
</html>
