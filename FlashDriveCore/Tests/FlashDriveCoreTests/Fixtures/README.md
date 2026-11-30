# Test fixtures

Each slice adds its own subfolder here (for example `rc/`, `argv/`, `logs/`, `rclone-version/`).
The whole folder is bundled with `.copy("Fixtures")`, so a test reads a fixture like this:

```swift
let url = try #require(Bundle.module.resourceURL)
    .appending(path: "Fixtures/rc/core-stats.json")
let data = try Data(contentsOf: url)
```

Fixtures hold no real secrets. Use obvious fakes such as `FIXTURE-SECRET-1`, so leak tests can grep for them.
