# meMusic Server

[![Server](https://github.com/marcusDenslow/memusic-server/actions/workflows/server.yml/badge.svg)](https://github.com/marcusDenslow/memusic-server/actions/workflows/server.yml)

This is the home server half of meMusic, a lossless music player I'm making for iPhone. You run it on a machine at home, and the app talks to it from wherever you are.

It does two things.

The first is getting music. You search from your phone, the server looks in the places you've set it up with, and it fetches what you pick. Built in, that's a folder of music you already have; anything else is a plugin, a small program of its own in its own container that the server talks to over HTTP (Server/README.md, "Plugins"). Nothing reaches the phone before it's been checked. Every file gets decoded once to make sure an iPhone can actually play it, and lossless files get a look at their spectrum, because a FLAC that's secretly an MP3 has a very obvious cliff where the encoder chopped off the top end. Fakes get thrown out and the next best copy is tried instead. Give it a free AcoustID key and it also listens to each song and looks its sound up, so an album that isn't what its name says goes the same way. Whatever passes shows up on your phone by itself, and an album the phone only had as MP3 can be swapped for a lossless copy under the same songs.

The second is newer: playing straight from the server. Everything it has shows up in the app, and songs come over as you play them instead of living on the phone. Useful once your library is bigger than your storage.

The iPhone app itself isn't open source. What's here is the server, the Swift package both sides share (models, the FLAC reader, ranking, the lossless check) and the plugin kit for writing sources.

## Running it

You need a machine that's always on and has Docker. If you want it to work away from home too, put the server and your phone on the same [Tailscale](https://tailscale.com) network.

    git clone https://github.com/marcusDenslow/memusic-server.git
    cd memusic-server/Server
    ./setup.sh
    docker compose up -d --build

setup.sh asks which sources you want, where your music is and which addresses the phone should use, and writes it all to a `.env` file. The first build compiles everything, so give it a few minutes.

Then pair your phone:

    docker compose exec memusic memusic pair

You get a code and a link. Open the link on the phone or type the code into the app.

[Server/README.md](Server/README.md) is the long version: reaching it from outside, inviting friends, the command line, updating, and how the lossless check works.

## About sources

What the server fetches, and from where, is up to whoever runs it, and so is the legal side. Downloading music you don't have the rights to is illegal in plenty of countries, Norway included. The folder source works on its own.

## Working on it

It's Swift 6 on [Hummingbird](https://github.com/hummingbird-project/hummingbird), and it builds on both Linux and macOS. For quick changes I run it straight on my Mac:

    cd Server
    MEMUSIC_LIBRARY_PATHS=~/Music swift run memusic serve

and only build the container to check things before deploying. `swift test` runs the tests, in `Server/` and in `Packages/MeMusicCore/`. GitHub runs them on Linux for every change, and builds and starts the container.

Pull requests are welcome. This repo is copied from a private one that has the app too, so I bring your change in there and it comes back with the next update, rather than being merged here. Some of this code is also in the app, so there's a short agreement to tick: [CONTRIBUTING.md](CONTRIBUTING.md).

Sources are plugins. If you'd like it to pull from somewhere else (Navidrome, a Bandcamp collection, whatever you've got) you implement one protocol and add one line where the sources get registered. The long guide has the details.

## License

Copyright (C) 2026 marcusDenslow. [AGPL-3.0](LICENSE). Use it, change it, run it. If you run a modified version for other people, share your changes: set `MEMUSIC_SOURCE_URL` to where your code is, and the app and the invite page link to it.
