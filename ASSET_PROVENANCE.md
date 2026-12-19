# Asset provenance

## Repository artwork

The app icons, interface illustrations, screenshots, and repository
specification chart tracked outside third-party directories are represented as
original project assets unless a nearby notice says otherwise. They are
licensed under the repository MIT license as software/documentation assets.

Contributors adding or replacing an asset must record:

- creator or upstream project;
- source URL or creation method;
- copyright holder;
- license and redistribution conditions; and
- whether people, trademarks, or private information appear.

## Generated promotional artwork

`Docs/Images/ios-local-llm-spec-chart.svg` is an original diagram assembled
from repository facts. The PNG is a raster rendering of that SVG. Neither file
contains model weights, screenshots of private data, or third-party logos.

## Companion app promotional artwork

`IOSLocalLLM/Assets.xcassets/vamp_app_icon.imageset/vamp_app_icon.png` is the
maintainer's companion app icon for **Vamp Control: Remote Desktop**
(`apps.apple.com/app/id6762654508`), included with the maintainer's permission
for the Settings cross-promotion card. It contains no user data or third-party
trademarks.

## Simulator screenshots

`Docs/Images/Screenshots/*.png` were captured on 29 July 2026 from an
iPhone 17 simulator running the repository's Debug source build. They are
unedited app UI captures created by the maintainer during repository
validation. The clean app state contains no user content, account identifiers,
tokens, local-network addresses, notifications, or downloaded model weights.
Apple's simulated iPhone chrome and SF Symbols appear only as necessary
interface context; Apple does not sponsor or endorse this project.

## Model family brand icons

`IOSLocalLLM/Assets.xcassets/ModelLogos/*.imageset/*.svg` are vector SVG icons
sourced from `@lobehub/icons-static-svg` ([lobehub/lobe-icons](https://github.com/lobehub/lobe-icons),
`qwen-color.svg` from v1.70.0; all other model family icons from v1.107.0),
copyright 2023 LobeHub, licensed under the MIT License
(`LICENSES/Lobe-Icons-MIT.txt`). Relative `1em` dimensions and `currentColor`
attributes were normalized to explicit `24`×`24` dimensions and template fill
values for Xcode `actool` compatibility. Icons depict third-party AI model
trademarks solely for nominative identification of models in the picker and
library; no affiliation or endorsement is implied.

## Excluded assets

AI model weights, compiled Core ML models, generated XCFrameworks, installers,
archives, and signing assets are excluded from Git. Screenshots submitted to
issues or pull requests must use synthetic data and remove notifications,
account identifiers, device names, tokens, and local-network addresses.
