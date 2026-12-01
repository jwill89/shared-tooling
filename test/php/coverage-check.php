<?php

declare(strict_types=1);

/**
 * Fails the run when line or method coverage in PHPUnit's clover report falls below
 * the floor. PHPUnit (and Pest) have no threshold of their own. The floor comes from the
 * command line, so each project keeps its own in composer.json.
 *
 *     "test:coverage": [
 *         "@php -d xdebug.mode=coverage vendor/bin/phpunit --coverage-clover .phpunit.cache/clover.xml",
 *         "@php ../shared/test/php/coverage-check.php .phpunit.cache/clover.xml --lines=95 --methods=88"
 *     ]
 *
 * The floor starts a little under what the suite reaches today; raise it as tests
 * land, never lower it.
 */

// Read by hand rather than with getopt(), which stops at the report's path and would
// miss the floors after it. Anything else on the line is a mistake, such as a misspelled
// floor that would otherwise hold nothing, so it stops the run.
$usage = "Usage: coverage-check.php <clover.xml> --lines=<percent> [--methods=<percent>]\n";
$file = '';
$floor = [];
foreach (array_slice($argv, 1) as $arg) {
    if (preg_match('/^--(lines|methods)=(\d+(?:\.\d+)?)$/', $arg, $m) === 1) {
        $floor[$m[1]] = (float) $m[2];
    } elseif (str_starts_with($arg, '-')) {
        fwrite(STDERR, "Unknown option '{$arg}'.\n{$usage}");
        exit(2);
    } elseif ($file !== '') {
        fwrite(STDERR, "One clover report only: '{$file}', then '{$arg}'.\n{$usage}");
        exit(2);
    } else {
        $file = $arg;
    }
}
if ($floor === [] || $file === '') {
    fwrite(STDERR, $usage);
    exit(2);
}

$report = is_file($file) ? simplexml_load_file($file) : false;
if ($report === false) {
    fwrite(STDERR, "No clover report at '{$file}'.\n");
    exit(1);
}

$metrics = $report->project->metrics;
$counts = [
    'lines' => [(int) $metrics['coveredstatements'], (int) $metrics['statements']],
    'methods' => [(int) $metrics['coveredmethods'], (int) $metrics['methods']],
];

// A report that counted nothing, as when no test ran or the coverage driver was off,
// measured nothing, so it fails rather than reading as full coverage.
$failed = false;
foreach ($floor as $kind => $min) {
    [$covered, $total] = $counts[$kind];
    if ($total === 0) {
        $failed = true;
        printf("%-7s nothing counted (floor %4.1f%%)  NO COVERAGE MEASURED\n", $kind, $min);
        continue;
    }
    $measured = 100 * $covered / $total;
    $ok = $measured >= $min;
    $failed = $failed || !$ok;
    printf("%-7s %5.1f%% (floor %4.1f%%)%s\n", $kind, $measured, $min, $ok ? '' : '  BELOW THE FLOOR');
}
exit($failed ? 1 : 0);
