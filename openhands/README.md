# OpenHands images for Curipet and Curipack

A daily GitHub build checks for a new OpenHands release, adds our tools, tests
that it starts, and publishes two private images:

| Image | Server |
|---|---|
| `ghcr.io/fullviodev/curipet-openhands:latest` | srv37-noble-usr01 (10.60.37.91) |
| `ghcr.io/fullviodev/curipack-openhands:latest` | srv4-noble-app02 (10.60.44.22) |

To update a server, use the update button in Dockhand. Each release is also
published under its version number, for going back.

The start scripts in `openhands/*/openhands/` are built into the images: change them here,
not on the servers.
