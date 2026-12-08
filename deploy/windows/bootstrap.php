<?php

/*
 * One-time (and idempotent) panel setup for the WSL test box, run by setup-wsl.sh inside
 * the panel container:  php < bootstrap.php
 *
 * Creates the "wsl" location and node, gives the node a set of allocations, and creates
 * (or reuses) an application API key for the egg smoke tests. Prints shell variable
 * assignments on stdout for setup-wsl.sh to save; progress goes to stderr.
 *
 * Reads: ADMIN_EMAIL (required), NODE_MEMORY, NODE_DISK, ALLOCATION_IP, ALLOCATION_PORTS.
 */

require '/app/vendor/autoload.php';
$app = require '/app/bootstrap/app.php';
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();

use Pterodactyl\Models\Node;
use Pterodactyl\Models\User;
use Pterodactyl\Models\ApiKey;
use Pterodactyl\Models\Location;
use Pterodactyl\Services\Acl\Api\AdminAcl;
use Pterodactyl\Services\Api\KeyCreationService;
use Pterodactyl\Services\Nodes\NodeCreationService;
use Pterodactyl\Services\Allocations\AssignmentService;
use Pterodactyl\Services\Locations\LocationCreationService;

const NAME = 'wsl';
const KEY_MEMO = 'ptero-ci egg smoke tests';

function say(string $message): void
{
    fwrite(STDERR, $message . PHP_EOL);
}

$email = getenv('ADMIN_EMAIL') ?: throw new RuntimeException('ADMIN_EMAIL is not set.');
$user = User::query()->where('email', $email)->firstOrFail();

$location = Location::query()->where('short', NAME)->first();
if (!$location) {
    $location = app(LocationCreationService::class)->handle(['short' => NAME, 'long' => 'Windows test box (WSL2)']);
    say("Created location {$location->short}.");
}

$node = Node::query()->where('name', NAME)->first();
if (!$node) {
    $node = app(NodeCreationService::class)->handle([
        'name' => NAME,
        'description' => 'Wings running in WSL2 on the Windows test box',
        'location_id' => $location->id,
        'public' => true,
        // Both the panel (host network) and the browser on Windows reach Wings at localhost.
        'fqdn' => 'localhost',
        'scheme' => 'http',
        'behind_proxy' => false,
        'memory' => (int) (getenv('NODE_MEMORY') ?: 16384),
        'memory_overallocate' => 0,
        'disk' => (int) (getenv('NODE_DISK') ?: 102400),
        'disk_overallocate' => 0,
        'daemonBase' => '/var/lib/pterodactyl/volumes',
        'daemonSFTP' => 2022,
        'daemonListen' => 8080,
        'upload_size' => 100,
        'maintenance_mode' => false,
    ]);
    say("Created node {$node->name} (id {$node->id}).");
}

if ($node->allocations()->count() === 0) {
    $ports = array_filter(array_map('trim', explode(',', getenv('ALLOCATION_PORTS') ?: '25565-25600,27015-27050,28015-28030,9987-9999')));
    app(AssignmentService::class)->handle($node, [
        'allocation_ip' => getenv('ALLOCATION_IP') ?: '0.0.0.0',
        'allocation_ports' => array_values($ports),
    ]);
    say('Created ' . $node->allocations()->count() . ' allocations.');
}

$key = ApiKey::query()
    ->where('user_id', $user->id)
    ->where('key_type', ApiKey::TYPE_APPLICATION)
    ->where('memo', KEY_MEMO)
    ->first();
if (!$key) {
    $permissions = [];
    foreach (AdminAcl::getResourceList() as $resource) {
        $permissions['r_' . $resource] = AdminAcl::READ | AdminAcl::WRITE;
    }
    $key = app(KeyCreationService::class)->setKeyType(ApiKey::TYPE_APPLICATION)->handle([
        'user_id' => $user->id,
        'memo' => KEY_MEMO,
        'allowed_ips' => [],
    ], $permissions);
    say('Created an application API key for the smoke tests.');
}

echo 'PTERO_NODE_ID=' . $node->id . PHP_EOL;
echo 'PTERO_USER_ID=' . $user->id . PHP_EOL;
echo 'PTERO_API_KEY=' . $key->identifier . decrypt($key->token) . PHP_EOL;
