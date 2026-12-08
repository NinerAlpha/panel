# Our eggs

Put eggs exported from the panel here, one folder per nest:

```
eggs/
  PineHosting Minecraft/
    egg-paper-custom.json
    egg-paper-custom.smoke.json   # optional smoke-test settings, see below
  PineHosting Rust/
    egg-rust-oxide.json
```

The folder name is the nest name. Every deploy of the Windows test box imports these with
`php artisan p:egg:import /app/eggs`: the nest is created if it is missing, and an egg
with the same name and author is updated in place rather than duplicated.

Edits to the stock eggs in `database/Seeders/eggs/` deploy too: the panel re-seeds them
each time it starts.

## Smoke-test settings

After a deploy, each changed egg is tested by installing a real server from it. To adjust
that test, add `<egg file name>.smoke.json` next to the egg:

```json
{
  "environment": { "STEAM_ACC": "anonymous" },
  "docker_image": "ghcr.io/pterodactyl/yolks:java_21",
  "memory": 4096,
  "disk": 20480,
  "timeout": 3600,
  "skip": false
}
```

Every key is optional. Use `environment` for required variables that have no default,
and `skip` for eggs that can't install unattended.
