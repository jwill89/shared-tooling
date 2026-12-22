<?php

declare(strict_types=1);

namespace SharedTooling\Taint;

use PhpParser\Node\Arg;
use PhpParser\Node\Expr\ArrayDimFetch;
use PhpParser\Node\Expr\FuncCall;
use PhpParser\Node\Expr\Variable;
use PhpParser\Node\Name;
use PhpParser\Node\Scalar\String_;
use Psalm\Plugin\EventHandler\Event\AddRemoveTaintsEvent;
use Psalm\Plugin\EventHandler\RemoveTaintsInterface;
use Psalm\Type\TaintKind;

/**
 * Trusts what whoever runs the server sets, which Psalm counts as input: the environment
 * (getenv, $_ENV) and a command's own arguments (getopt, $argv). Nothing a request brings is
 * here: $_SERVER stays untrusted, since its HTTP_ entries are the request's headers, and so
 * does getenv() for one of those, which it gives under a web server.
 */
final class ServerSettings implements RemoveTaintsInterface
{
    public static function removeTaints(AddRemoveTaintsEvent $event): int
    {
        $expression = $event->getExpr();
        $fetched = $expression;
        while ($fetched instanceof ArrayDimFetch) {
            $fetched = $fetched->var;
        }
        $trusted = match (true) {
            $fetched instanceof FuncCall => $fetched->name instanceof Name
                && in_array($fetched->name->toLowerString(), ['getenv', 'getopt'], true)
                && !self::readsHeader($fetched),
            $fetched instanceof Variable => in_array($fetched->name, ['_ENV', 'argv'], true),
            default => false,
        };

        return $trusted ? TaintKind::ALL_INPUT : 0;
    }

    private static function readsHeader(FuncCall $call): bool
    {
        $name = ($call->args[0] ?? null) instanceof Arg ? $call->args[0]->value : null;

        return $name instanceof String_ && str_starts_with(strtoupper($name->value), 'HTTP_');
    }
}
