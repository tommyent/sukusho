import Testing

/// The editors' one shared Core Image context: closing one editor must not clear
/// the caches another is still drawing with.
struct EditorCIContextTests {
    @Test func cachesClearOnlyOnceTheLastEditorCloses() {
        EditorCIContext.editorOpened()
        EditorCIContext.editorOpened()
        // An export or a canvas letting go while editors are open leaves the caches.
        #expect(!EditorCIContext.clearCachesIfIdle())
        #expect(!EditorCIContext.editorClosed())
        #expect(EditorCIContext.editorClosed())
        #expect(EditorCIContext.clearCachesIfIdle())

        // A stray close doesn't drive the count below zero, so the next editor still counts.
        EditorCIContext.editorClosed()
        EditorCIContext.editorOpened()
        #expect(!EditorCIContext.clearCachesIfIdle())
        #expect(EditorCIContext.editorClosed())
    }
}
