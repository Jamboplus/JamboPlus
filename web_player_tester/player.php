<?php
declare(strict_types=1);

$defaultPackage = 'com.jamboplus';
$packageName = trim((string)($_GET['pkg'] ?? $_GET['package'] ?? $_POST['pkg'] ?? $defaultPackage));
$targetUrl = trim((string)($_GET['url'] ?? $_GET['target'] ?? ''));

if (empty($targetUrl)) {
    http_response_code(400);
    exit('Stream URL required');
}

$parsedOrigin = parse_url($targetUrl);
$baseOrigin   = ($parsedOrigin['scheme'] ?? 'https') . '://' . ($parsedOrigin['host'] ?? '');
$baseHost     = $baseOrigin . rtrim(dirname($parsedOrigin['path'] ?? '/'), '/');
$scriptName   = basename($_SERVER['SCRIPT_NAME'] ?? 'player.php');

function forwardStreamRequest(string $url, string $pkg, string $referer, ?string $postBody = null, bool $isBinary = false): array {
    $ch = curl_init($url);
    $headers = [
        'User-Agent: Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
        'X-Requested-With: ' . $pkg,
        'Referer: ' . $referer . '/',
        'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
    ];

    if ($postBody !== null) {
        curl_setopt($ch, CURLOPT_POST, true);
        curl_setopt($ch, CURLOPT_POSTFIELDS, $postBody);
        if ($isBinary) $headers[] = 'Content-Type: application/octet-stream';
    }

    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_HTTPHEADER     => $headers,
        CURLOPT_FOLLOWLOCATION => true,
        CURLOPT_SSL_VERIFYPEER => false,
        CURLOPT_SSL_VERIFYHOST => false,
        CURLOPT_TIMEOUT        => 20
    ]);

    $body = curl_exec($ch);
    $code = (int)curl_getinfo($ch, CURLINFO_HTTP_CODE);
    $mime = (string)curl_getinfo($ch, CURLINFO_CONTENT_TYPE);
    $effectiveUrl = (string)curl_getinfo($ch, CURLINFO_EFFECTIVE_URL);
    curl_close($ch);

    return [
        'code' => $code,
        'mime' => $mime,
        'effective_url' => $effectiveUrl,
        'body' => (string)$body
    ];
}

// License Proxy Forwarder
if (isset($_GET['proxy_license']) || isset($_GET['license_url'])) {
    $licenseUrl  = (string)($_GET['license_url'] ?? $_GET['url'] ?? '');
    $base        = rtrim((string)($_GET['base'] ?? $baseOrigin), '/');
    $licensePath = $base . '/license_proxy.php?url=' . urlencode($licenseUrl);

    $res = forwardStreamRequest($licensePath, $packageName, $baseOrigin, file_get_contents('php://input'), true);
    http_response_code($res['code']);
    if ($res['mime']) header('Content-Type: ' . $res['mime']);
    header('Access-Control-Allow-Origin: *');
    header('Access-Control-Allow-Methods: POST, GET, OPTIONS');
    header('Access-Control-Allow-Headers: *');
    echo $res['body'];
    exit;
}

// Token Refresh Forwarder
if (isset($_GET['ajax']) || isset($_GET['refresh']) || isset($_GET['api'])) {
    $sep = (strpos($targetUrl, '?') !== false) ? '&' : '?';
    $refreshUrl = $targetUrl . $sep . 'ajax=1&refresh=1&_t=' . (string)($_GET['_t'] ?? round(microtime(true) * 1000));

    $res = forwardStreamRequest($refreshUrl, $packageName, $baseOrigin);
    http_response_code($res['code']);
    header('Content-Type: application/json; charset=utf-8');
    header('Access-Control-Allow-Origin: *');
    echo $res['body'];
    exit;
}

// Main Player
$res = forwardStreamRequest($targetUrl, $packageName, $baseOrigin);
http_response_code($res['code']);

if ($res['code'] !== 200 || empty($res['body'])) {
    header('Content-Type: text/html; charset=utf-8');
    echo "<div style='background:#111;color:#fff;padding:20px;font-family:sans-serif;'>Stream unavailable (HTTP {$res['code']})</div>";
    exit;
}

$html = $res['body'];

$isDirectStream = preg_match('/\.(m3u8|mpd)(\?.*)?$/i', $res['effective_url']) ||
                  str_contains($res['mime'], 'application/dash+xml') ||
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
                    console.error('Error loading stream:', e);
                }
            });
        </script>
    </body>
    </html>
    <?php
    exit;
}

$localOrigin  = ((!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') ? 'https' : 'http') . '://' . ($_SERVER['HTTP_HOST'] ?? '127.0.0.1:8080');

// Rewrite DRM license endpoint with absolute local origin
$html = str_replace(
    "'license_proxy.php?url='",
    "'" . $localOrigin . '/' . $scriptName . "?proxy_license=1&pkg=" . urlencode($packageName) . "&base=" . urlencode($baseHost) . "&license_url='",
    $html
);

// Rewrite root-relative API and check endpoints so they resolve to upstream server
$html = preg_replace('/window\.__API_URL__\s*=\s*["\'](\/[^"\']+)["\']/', 'window.__API_URL__ = "' . $baseOrigin . '$1"', $html);
$html = preg_replace('/window\.__CHECK_URL__\s*=\s*["\'](\/[^"\']+)["\']/', 'window.__CHECK_URL__ = "' . $baseOrigin . '$1"', $html);

// Remove anti-devtools killswitch script so it doesn't wipe iframe playback
$html = preg_replace('/<!--\s*K2 ANTI-INSPECT.*?<\/script>/s', '<!-- shield bypassed -->', $html);

// Route API & token refresh through local proxy with absolute local origin
$apiProxy = $localOrigin . '/' . $scriptName . '?url=' . urlencode($targetUrl) . '&pkg=' . urlencode($packageName) . '&api=1';
$html = preg_replace('/window\.__API_URL__\s*=\s*["\'][^"\']+["\']/', 'window.__API_URL__ = ' . json_encode($apiProxy), $html);

// Inject base origin for relative assets
if (!str_contains($html, '<base href=')) {
    $html = preg_replace('/<head[^>]*>/i', '$0' . "\n<base href=\"" . htmlspecialchars($baseOrigin) . "/\">", $html, 1);
}

header('Access-Control-Allow-Origin: *');
header('Access-Control-Allow-Methods: GET, POST, OPTIONS');
header('Access-Control-Allow-Headers: *');
if ($res['mime']) header('Content-Type: ' . $res['mime']);
echo $html;
