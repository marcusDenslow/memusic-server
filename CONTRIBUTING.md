# Contributing

Pull requests are welcome. For anything big, open an issue first so you don't build something I can't use.

This repo is copied from a private one that also has the iPhone app. I bring your change in there, and it comes back here with the next update instead of being merged. You're credited in the commit.

## The contributor agreement

The server is AGPL-3.0, and the iPhone app is closed source. They share some code: everything in `Packages/MeMusicCore` is also part of the app. The AGPL alone wouldn't let me put your change in the app, so I need your permission for that.

By ticking the box in the pull request, you agree to this:

1. **It's yours to give.** You wrote the change, or you have the right to submit it. If any of it comes from somewhere else, you say where in the pull request, and under which license. If your employer has rights to what you write, you have their permission.
2. **You keep your copyright.** You can use your change anywhere else, however you like.
3. **You let me use it under any license.** You give the maintainer (marcusDenslow on GitHub), and whoever takes over the project, a perpetual, worldwide, non-exclusive, royalty-free, irrevocable license to use, copy, change, publish, distribute, sell, sublicense and relicense your change, under the AGPL or any other terms, including in the closed-source meMusic app. The same goes for any patents you hold that your change would otherwise infringe.
4. **It stays open here.** A version of this server published here with your change in it is available under the AGPL-3.0.
5. **No warranty.** You provide the change as it is, and don't have to support it.

If you'd rather not agree, an issue describing the bug or the idea helps just as much.

## Before you send it

`swift test` runs the tests, in `Server/` and in `Packages/MeMusicCore/`. GitHub runs them on Linux too.
