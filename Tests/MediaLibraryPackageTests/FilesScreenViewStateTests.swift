import Foundation
import Testing
@testable import MediaLibrary

@MainActor
struct FilesScreenViewStateTests {
    @Test("debug alert fields, file imports, folder removal copy, and reachability probe names")
    func viewStateContracts() {
        let state = FilesScreenViewState()
        #expect(state.applyDebugAlertField(.newFolderName, value: "Hidden") == false && state.newFolderName.isEmpty)
        state.isCreatingFolder = true
        #expect(state.applyDebugAlertField(.newFolderName, value: "Visible") && state.newFolderName == "Visible")
        #expect(state.applyDebugAlertField(.renameFolderName, value: "Wrong") == false && state.renamedFolderName.isEmpty)

        let first = URL(fileURLWithPath: "/tmp/first.mkv")
        let second = URL(fileURLWithPath: "/tmp/second.mkv")
        #expect(FilesScreenFileImportKind.mediaFiles.action(for: [first, second]) == .addFiles([first, second]))
        #expect(FilesScreenFileImportKind.folder.action(for: [first]) == .addFolder(first))
        #expect(FilesScreenFileImportKind.folder.action(for: []) == .addFiles([]))

        #expect(
            FilesScreen.removeFolderConfirmation
                == "Remove this library folder and its subfolders? Their media references will move to the parent location. Original media will not be changed."
        )
        #expect(FilesScreenReachabilityAction.sourceConnection(.webDAV, .connect).probeName == "sourceConnection.webDAV.connect")
        #expect(FilesScreenReachabilityAction.manage(.selectMultiple).probeName == "manage.selectMultiple")
        #expect(FilesScreenReachabilityAction.sidebarAddSource(.smb).probeName == "sidebar.add.smb")
    }
}
