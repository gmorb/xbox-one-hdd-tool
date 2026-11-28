# Releasing

1. Set `$AppVersion` in `src/XboxHddTool.ps1` to the new version, for example `1.6.0`.
2. Add a section to `CHANGELOG.md`.
3. Build: `./build.sh 1.6.0`. You can also run the **Build release assets** workflow on GitHub, which uploads `dist/` as an artifact.
4. Test on a real Windows PC before publishing:
   - Install the MSI. Start the app from the Start menu, and check that Windows asks for admin rights and the window opens.
   - Create a 500 GB test drive and build it with **new drive**.
   - Run the Portable EXE once.
   - Uninstall from Settings > Apps.
5. Copy `dist/XboxHddTool-<version>-Manual.pdf` to `docs/Xbox-One-HDD-Tool-Manual.pdf` and commit.
6. Tag and publish:
   ```sh
   git tag -a v1.6.0 -m "Xbox One HDD Tool 1.6.0"
   git push origin v1.6.0
   gh release create v1.6.0 dist/* --title "Xbox One HDD Tool 1.6.0" --notes-file <notes.md>
   ```

The MSI `UpgradeCode` in `installer/XboxHddTool.wxs` must never change: installing a newer MSI replaces the older version because of it.
