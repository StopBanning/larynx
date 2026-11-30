import Testing
@testable import LarynxText

@Test func spokenFileNamesTakeTheProjectsSpelling() {
    let screen = ["UserService.ts", "slashJoiner", "ListenSession", "Tidy.swift", "user_profile.py", "api-client.ts"]
    let cases: [(String, String)] = [
        ("Update the error handling in user service.ts to match", "Update the error handling in UserService.ts to match"),
        ("Look at the slash joiner function", "Look at the slashJoiner function"),
        ("The bug is inside listen session", "The bug is inside ListenSession"),
        ("Open tidy.swift", "Open Tidy.swift"),
        ("Check user profile.py and api client.ts", "Check user_profile.py and api-client.ts"),
        ("Rename userservice.ts", "Rename UserService.ts"),
    ]
    for (said, written) in cases { #expect(CodeNames.apply(said, names: screen) == written) }
}

@Test func codeNamesLeaveOrdinaryWordsAlone() {
    let screen = ["isEnabled", "hasValue", "Session", "Settings.swift", "getStarted"]
    for said in ["The toggle is enabled now", "It has value for us", "The session ended", "Open the settings", "Let's get started"] {
        #expect(CodeNames.apply(said, names: screen) == said)
    }
    // Part of a longer name or a path is not the name.
    #expect(CodeNames.apply("See src/user service.ts", names: ["UserService.ts"]) == "See src/user service.ts")
    #expect(CodeNames.apply("Open user service.test.ts", names: ["UserService.ts"]) == "Open user service.test.ts")
}

@Test func namesSplitIntoTheWordsYouSay() {
    #expect(CodeNames.spokenParts("UserService.ts")! == (["user", "service"], "ts"))
    #expect(CodeNames.spokenParts("URLSession")! == (["url", "session"], nil))
    #expect(CodeNames.spokenParts("max_retries")! == (["max", "retries"], nil))
    #expect(CodeNames.spokenParts("Session") == nil)
    #expect(CodeNames.spokenParts("v1.2") == nil)
}

@Test func commonFilesAreWrittenTheUsualWay() {
    #expect(CodeWords.apply("check the read me dot md") == "check the README.md")
    #expect(CodeWords.apply("add it to the change log dot md") == "add it to the CHANGELOG.md")
    #expect(CodeWords.apply("update claude dot md and the docker file") == "update CLAUDE.md and the Dockerfile")
    #expect(CodeWords.apply("add it to dot git ignore") == "add it to .gitignore")
}
