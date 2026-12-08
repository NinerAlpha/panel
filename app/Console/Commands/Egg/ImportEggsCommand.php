<?php

namespace Pterodactyl\Console\Commands\Egg;

use Pterodactyl\Models\Egg;
use Pterodactyl\Models\Nest;
use Illuminate\Console\Command;
use Illuminate\Http\UploadedFile;
use Pterodactyl\Services\Nests\NestCreationService;
use Pterodactyl\Services\Eggs\Sharing\EggImporterService;
use Pterodactyl\Services\Eggs\Sharing\EggUpdateImporterService;

/**
 * Imports (or updates) eggs from JSON files on disk. Unless --nest is given, each egg is
 * placed in a nest named after the directory that holds its file, and that nest is
 * created if it does not exist yet. An egg already in the nest with the same name and
 * author is updated in place, so running the command again is safe. Files ending in
 * .smoke.json are skipped when searching a directory.
 */
class ImportEggsCommand extends Command
{
    protected $signature = 'p:egg:import
                            {path* : Egg JSON files, or directories to search for them recursively.}
                            {--nest= : Put every egg in this nest instead of one named after its directory.}';

    protected $description = 'Import or update eggs from JSON files, creating their nests as needed.';

    public function __construct(
        private NestCreationService $nestCreationService,
        private EggImporterService $importerService,
        private EggUpdateImporterService $updateImporterService,
    ) {
        parent::__construct();
    }

    public function handle(): int
    {
        $files = [];
        foreach ($this->argument('path') as $path) {
            if (is_dir($path)) {
                $iterator = new \RecursiveIteratorIterator(new \RecursiveDirectoryIterator($path, \FilesystemIterator::SKIP_DOTS));
                foreach ($iterator as $file) {
                    // *.smoke.json files hold settings for the egg smoke test, not eggs.
                    $name = strtolower($file->getFilename());
                    if ($file->isFile() && str_ends_with($name, '.json') && !str_ends_with($name, '.smoke.json')) {
                        $files[] = $file->getPathname();
                    }
                }
            } elseif (is_file($path)) {
                $files[] = $path;
            } else {
                $this->error("No such file or directory: $path");

                return self::FAILURE;
            }
        }

        sort($files);
        $failed = 0;

        foreach ($files as $path) {
            try {
                $decoded = json_decode(file_get_contents($path), true, 512, JSON_THROW_ON_ERROR);
                $nest = $this->findOrCreateNest($this->option('nest') ?: basename(dirname($path)));

                $egg = $nest->eggs()
                    ->where('author', $decoded['author'] ?? null)
                    ->where('name', $decoded['name'] ?? null)
                    ->first();

                $upload = new UploadedFile($path, basename($path), 'application/json');
                if ($egg instanceof Egg) {
                    $egg = $this->updateImporterService->handle($egg, $upload);
                    $this->info("Updated [$nest->name] $egg->name (egg $egg->id) from $path");
                } else {
                    $egg = $this->importerService->handle($upload, $nest->id);
                    $this->info("Created [$nest->name] $egg->name (egg $egg->id) from $path");
                }
            } catch (\Throwable $exception) {
                ++$failed;
                $this->error("Failed to import $path: " . $exception->getMessage());
            }
        }

        $this->line(sprintf('%d egg file(s) processed, %d failed.', count($files), $failed));

        return $failed === 0 ? self::SUCCESS : self::FAILURE;
    }

    private function findOrCreateNest(string $name): Nest
    {
        return Nest::query()->where('name', $name)->first()
            ?? $this->nestCreationService->handle(['name' => $name, 'description' => 'Imported by p:egg:import']);
    }
}
