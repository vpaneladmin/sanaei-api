<?php
declare(strict_types=1);
// No migrations, implicit SQLite file creation, or application data in output.
if (PHP_SAPI !== 'cli') { exit(1); }
$db = $argv[1] ?? '/etc/x-ui/x-ui.db';
if (!is_file($db) || !is_readable($db)) {
    fwrite(STDERR, "Cannot read the existing x-ui SQLite database.\n");
    exit(1);
}
if (isset($argv[2]) && (!is_writable($db) || !is_writable(dirname($db)))) {
    fwrite(STDERR, "SQLite requires write access to the database and its journal directory.\n");
    exit(1);
}
$pdo = new PDO('sqlite:'.$db, null, null, [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
$pdo->exec('PRAGMA busy_timeout=5000');
$pdo->exec('PRAGMA query_only=ON');
foreach ([
    'inbounds' => ['id', 'settings', 'tag'],
    'client_traffics' => ['id','inbound_id','email','enable','up','down','total','expiry_time','reset'],
] as $table => $expected) {
    $actual = array_column($pdo->query("PRAGMA table_info($table)")->fetchAll(PDO::FETCH_ASSOC), 'name');
    $missing = array_diff($expected, $actual);
    if ($missing) {
        fwrite(STDERR, "Unsupported x-ui schema. Missing in $table: ".implode(', ', $missing)."\n");
        exit(1);
    }
}
echo "x-ui SQLite schema OK\n";
