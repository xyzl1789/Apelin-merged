import Foundation

// MARK: - BranchMenuTree

func runBranchMenuTreeTests() {
    func branch(_ name: String, _ title: String? = nil) -> BranchMenuTree {
        .branch(name: name, title: title ?? name)
    }
    precondition(BranchMenuTree.items(for: []) == [])
    let few = ["main", "feature/b", "feature/a", "v10", "v9"]
    precondition(BranchMenuTree.items(for: few) == [branch("feature/a"), branch("feature/b"), branch("main"), branch("v9"), branch("v10")], "a short list stays flat")

    let loose = (1 ... 8).map { "topic\($0)" }
    let long = loose + ["fix/one", "fix/two/deep", "feature/only", "/odd"]
    precondition(BranchMenuTree.items(for: long) == [
        branch("/odd"), branch("feature/only"), .folder(title: "fix/", items: [branch("fix/one", "one"), branch("fix/two/deep", "two/deep")]),
    ] + loose.map { branch($0) }, "\(BranchMenuTree.items(for: long))")

    // Folders open again inside while they are long, and every branch is somewhere, under its whole name.
    let many = (1 ... 30).map { "user/\($0 % 2 == 0 ? "ann" : "bo")/b\($0)" }
    guard case let .folder(title, people)? = BranchMenuTree.items(for: many).first else { preconditionFailure("no folder") }
    precondition(title == "user/" && people.count == 2)
    func names(_ items: [BranchMenuTree]) -> [String] {
        items.flatMap { item in
            switch item {
            case let .branch(name, _): [name]
            case let .folder(_, items): names(items)
            }
        }
    }
    precondition(names(people).sorted() == many.sorted())
    print("ok: BranchMenuTree")
}
