//! What the compiler sees: files on disk, with the editor's unsaved text laid over them.
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::thread::JoinHandle;

use parking_lot::{Mutex, RwLock};
use typst::diag::FileResult;
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt, World};
use typst_kit::datetime::Time;
use typst_kit::downloader::SystemDownloader;
use typst_kit::files::{FileLoader, FileStore, FsRoot, SystemFiles};
use typst_kit::fonts::{self, FontStore};
use typst_kit::packages::SystemPackages;

fn find_fonts() -> FontStore {
    let mut store = FontStore::new();
    store.extend(fonts::system());
    store.extend(fonts::embedded());
    store
}

static FONTS: Mutex<Option<JoinHandle<FontStore>>> = Mutex::new(None);

/// Start looking for fonts, which takes a while, before there's a document to need them.
pub fn warm_up() {
    *FONTS.lock() = Some(std::thread::spawn(find_fonts));
}

pub struct Overlay {
    disk: SystemFiles,
    unsaved: RwLock<HashMap<FileId, Bytes>>,
}

impl FileLoader for Overlay {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        if let Some(text) = self.unsaved.read().get(&id) {
            return Ok(text.clone());
        }
        self.disk.load(id)
    }
}

pub struct PreviewWorld {
    library: LazyHash<Library>,
    fonts: FontStore,
    files: FileStore<Overlay>,
    root: PathBuf,
    main: FileId,
    time: Time,
}

impl PreviewWorld {
    pub fn new(root: &Path, main: &Path) -> Result<Self, String> {
        let store = FONTS.lock().take().and_then(|t| t.join().ok()).unwrap_or_else(find_fonts);
        let packages = SystemPackages::new(SystemDownloader::new("typst-preview"));
        let disk = SystemFiles::new(FsRoot::new(root.to_path_buf()), packages);
        Ok(Self {
            library: LazyHash::new(Library::default()),
            fonts: store,
            files: FileStore::new(Overlay { disk, unsaved: RwLock::default() }),
            main: file_id(root, main)?,
            root: root.to_path_buf(),
            time: Time::system(),
        })
    }

    /// Another document, perhaps in another project (the fonts are kept: scanning them is slow).
    pub fn open(&mut self, root: &Path, main: &Path) -> Result<(), String> {
        let id = file_id(root, main)?;
        if root != self.root {
            let packages = SystemPackages::new(SystemDownloader::new("typst-preview"));
            let disk = SystemFiles::new(FsRoot::new(root.to_path_buf()), packages);
            self.files = FileStore::new(Overlay { disk, unsaved: RwLock::default() });
            self.root = root.to_path_buf();
        }
        self.main = id;
        Ok(())
    }

    pub fn id(&self, path: &Path) -> Option<FileId> {
        file_id(&self.root, path).ok()
    }

    pub fn path(&self, id: FileId) -> Option<PathBuf> {
        self.files.loader().disk.resolve(id).ok()
    }

    /// The files the last compile read, that aren't open in the editor.
    pub fn disk_files(&mut self) -> Vec<PathBuf> {
        let (loader, ids) = self.files.dependencies();
        let unsaved = loader.unsaved.read();
        ids.filter(|id| !unsaved.contains_key(id)).filter_map(|id| loader.disk.resolve(id).ok()).collect()
    }

    /// The project's own files (not packages') the last compile read.
    pub fn project_files(&mut self) -> Vec<FileId> {
        self.files.dependencies().1.filter(|id| *id.root() == VirtualRoot::Project).collect()
    }

    pub fn uses(&mut self, path: &Path) -> bool {
        let Some(id) = self.id(path) else { return false };
        self.files.dependencies().1.any(|d| d == id)
    }

    /// The editor's text for a file (None: back to what's on disk).
    pub fn set_text(&mut self, path: &Path, text: Option<String>) -> Result<(), String> {
        let id = file_id(&self.root, path)?;
        let mut unsaved = self.files.loader().unsaved.write();
        match text {
            Some(t) => unsaved.insert(id, Bytes::from_string(t)),
            None => unsaved.remove(&id),
        };
        Ok(())
    }

    /// Before each compile: look at every file again (unchanged ones cost next to nothing).
    pub fn refresh(&mut self) {
        self.files.reset();
        self.time.reset();
    }
}

fn file_id(root: &Path, path: &Path) -> Result<FileId, String> {
    let v = VirtualPath::virtualize(root, path).map_err(|e| format!("{}: {e:?}", path.display()))?;
    Ok(RootedPath::new(VirtualRoot::Project, v).intern())
}

impl World for PreviewWorld {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }
    fn book(&self) -> &LazyHash<FontBook> {
        self.fonts.book()
    }
    fn main(&self) -> FileId {
        self.main
    }
    fn source(&self, id: FileId) -> FileResult<Source> {
        self.files.source(id)
    }
    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.files.file(id)
    }
    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }
    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        self.time.today(offset)
    }
}


impl typst_ide::IdeWorld for PreviewWorld {
    fn upcast(&self) -> &dyn World {
        self
    }
}
