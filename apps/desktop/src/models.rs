//! Speech models that run on this computer. Nothing is sent anywhere; the only network
//! use is the download the user asks for, checked against a fixed hash.

use sha2::{Digest, Sha256};
use sherpa_onnx::{OfflineRecognizerConfig, OfflineTransducerModelConfig};
use std::{
    fs::{self, File},
    io::{self, BufReader, Read, Write},
    path::{Path, PathBuf},
};

const PARAKEET: &str = concat!(
    "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/",
    "resolve/1b9656b62082e659d631466eedad15e7fa75b2e0"
);
const RELEASES: &str = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models";

#[derive(Debug, PartialEq)]
enum Kind {
    // Byte length and SHA-256 in the same order as the recognizer files.
    Parakeet(&'static [(u64, &'static str)]),
    Moonshine(&'static str),
}

#[derive(Debug, PartialEq)]
pub struct Model {
    pub id: &'static str,
    pub name: &'static str,
    pub about: &'static str,
    kind: Kind,
    archive: &'static str,
    pub megabytes: u64,
    files: &'static [&'static str],
}

pub const ALL: [Model; 2] = [
    Model {
        id: "parakeet-v3",
        name: "Parakeet v3",
        about: "25 European languages. By NVIDIA, CC BY 4.0.",
        kind: Kind::Parakeet(&[
            (653312901, "75746d7d8c3c386eb12e4a853f97bc821c577f2635aba078777ed3466c5dfd2f"),
            (11845274, "0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5"),
            (6355277, "cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98"),
            (93939, "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d"),
        ]),
        archive: "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8",
        megabytes: 672,
        files: &["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"],
    },
    Model {
        id: "moonshine-tiny",
        name: "Moonshine Tiny",
        about: "English only, for older computers. By Useful Sensors, MIT.",
        kind: Kind::Moonshine("d5fe6ec4334fef36255b2a4010412cad4c007e33103fec62fb5d17cad88086f2"),
        archive: "sherpa-onnx-moonshine-tiny-en-int8",
        megabytes: 108,
        files: &[
            "preprocess.onnx",
            "encode.int8.onnx",
            "uncached_decode.int8.onnx",
            "cached_decode.int8.onnx",
            "tokens.txt",
        ],
    },
];

fn folder() -> PathBuf {
    std::env::var_os("MERCURIUS_MODELS").map(PathBuf::from).unwrap_or_else(|| {
        dirs::data_local_dir().unwrap_or_default().join("mercurius").join("models")
    })
}

impl Model {
    pub fn find(id: &str) -> Option<&'static Self> {
        ALL.iter().find(|m| m.id == id)
    }

    pub fn is_installed(&self) -> bool {
        self.installed_in(&folder())
    }

    fn installed_in(&self, root: &Path) -> bool {
        let home = root.join(self.archive);
        self.files.iter().enumerate().all(|(i, name)| {
            let Ok(meta) = home.join(name).metadata() else { return false };
            meta.is_file()
                && match self.kind {
                    Kind::Parakeet(files) => files.get(i).is_some_and(|f| f.0 == meta.len()),
                    Kind::Moonshine(_) => meta.len() > 0,
                }
        })
    }

    pub(crate) fn config(&self) -> OfflineRecognizerConfig {
        let file = |i: usize| {
            Some(folder().join(self.archive).join(self.files[i]).to_string_lossy().into_owned())
        };
        let mut config = OfflineRecognizerConfig::default();
        let model = &mut config.model_config;
        match self.kind {
            Kind::Parakeet(_) => {
                model.transducer = OfflineTransducerModelConfig {
                    encoder: file(0),
                    decoder: file(1),
                    joiner: file(2),
                };
                model.model_type = Some("nemo_transducer".into());
            }
            Kind::Moonshine(_) => {
                model.moonshine.preprocessor = file(0);
                model.moonshine.encoder = file(1);
                model.moonshine.uncached_decoder = file(2);
                model.moonshine.cached_decoder = file(3);
            }
        }
        model.tokens = file(self.files.len() - 1);
        // More threads than this stop helping and starve everything else.
        let cores = std::thread::available_parallelism().map_or(1, usize::from);
        model.num_threads = cores.min(4) as i32;
        config
    }

    /// Downloads, checks and unpacks. `progress` gets a share from 0 to 1.
    pub fn install(&self, progress: impl Fn(f32)) -> Result<(), String> {
        let agent = client();
        self.fetch(&folder(), progress, |url| {
            Ok(agent.get(url).call().map_err(io::Error::other)?.into_body().into_reader())
        })
        .map_err(|e| format!("{} can't be downloaded: {e}", self.name))
    }

    fn fetch<R: Read>(
        &self,
        root: &Path,
        progress: impl Fn(f32),
        mut get: impl FnMut(&str) -> io::Result<R>,
    ) -> io::Result<()> {
        fs::create_dir_all(root)?;
        // A process exit releases the lock, even if it leaves a partial download behind.
        // Keep the lock file in place so all copies lock the same inode.
        let lock = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(root.join(format!("{}.lock", self.archive)))?;
        lock.try_lock().map_err(io::Error::other)?;
        let prefix = format!("{}.partial-", self.archive);
        for entry in fs::read_dir(root)? {
            let entry = entry?;
            let name = entry.file_name();
            if entry.file_type()?.is_dir() && name.to_string_lossy().starts_with(&prefix) {
                let previous = entry.path().join("previous");
                let home = root.join(self.archive);
                if previous.exists() && !home.exists() {
                    fs::rename(previous, home)?;
                }
                fs::remove_dir_all(entry.path())?;
            }
        }
        let work = tempfile::Builder::new().prefix(&prefix).tempdir_in(root)?;
        let staged = work.path().join(self.archive);
        let mut done = 0;
        let mut download = |url: &str, path: &Path, hash: &str| {
            verified_file(get(url)?, path, hash, |count| {
                done += count;
                progress((done as f32 / (self.megabytes * 1_000_000) as f32).min(1.0));
            })
        };
        match self.kind {
            Kind::Parakeet(files) => {
                fs::create_dir(&staged)?;
                for (name, (_, hash)) in self.files.iter().zip(files) {
                    let url = format!("{PARAKEET}/{name}");
                    download(&url, &staged.join(name), hash)?;
                }
            }
            Kind::Moonshine(hash) => {
                let packed = work.path().join("archive.tar.bz2");
                let url = format!("{RELEASES}/{}.tar.bz2", self.archive);
                download(&url, &packed, hash)?;
                let archive = bzip2::read::BzDecoder::new(BufReader::new(File::open(packed)?));
                tar::Archive::new(archive).unpack(work.path())?;
            }
        }
        if !self.installed_in(work.path()) {
            return Err(io::Error::other("the model is incomplete"));
        }
        let home = root.join(self.archive);
        if !home.exists() {
            return fs::rename(staged, home);
        }
        let previous = work.path().join("previous");
        fs::rename(&home, &previous)?;
        if let Err(error) = fs::rename(staged, &home) {
            if fs::rename(previous, home).is_err() {
                // Preserve the old installation even if another installer won the race.
                _ = work.keep();
            }
            return Err(error);
        }
        Ok(())
    }
}

fn verified_file(
    mut body: impl Read,
    path: &Path,
    expected: &str,
    mut progress: impl FnMut(u64),
) -> io::Result<()> {
    let (mut file, mut hash) = (File::create(path)?, Sha256::new());
    let mut buffer = vec![0; 1 << 16];
    loop {
        let count = body.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        file.write_all(&buffer[..count])?;
        hash.update(&buffer[..count]);
        progress(count as u64);
    }
    let hash: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if hash != expected {
        return Err(io::Error::other("the file isn't the one expected"));
    }
    Ok(())
}

fn client() -> ureq::Agent {
    // The system's own certificates, so it works behind a company's proxy too.
    let tls =
        ureq::tls::TlsConfig::builder().root_certs(ureq::tls::RootCerts::PlatformVerifier).build();
    ureq::Agent::config_builder().tls_config(tls).build().into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parakeet_requests_a_pinned_encoder_and_rejects_wrong_bytes() {
        let root = tempfile::tempdir().unwrap();
        let model = &ALL[0];
        let mut requested = String::new();
        let result = model.fetch(
            root.path(),
            |_| {},
            |url| {
                requested = url.to_owned();
                Ok(&b"truncated"[..])
            },
        );
        assert!(result.is_err());
        assert!(!model.installed_in(root.path()));
        assert!(requested.ends_with(concat!(
            "/resolve/1b9656b62082e659d631466eedad15e7fa75b2e0/",
            "encoder.int8.onnx"
        )));
    }

    #[test]
    fn only_a_complete_verified_download_is_visible() {
        const ABC: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        let root = tempfile::tempdir().unwrap();
        let mut model = ALL.into_iter().next().unwrap();
        model.kind = Kind::Parakeet(&[(3, ABC); 4]);
        let root = root.path();
        let mut count = 0;
        let result = model.fetch(
            root,
            |_| assert!(!model.installed_in(root)),
            |_| {
                count += 1;
                Ok(if count == 4 { &b"bad"[..] } else { &b"abc"[..] })
            },
        );
        assert!(result.is_err());
        assert_eq!(count, 4);
        assert!(!model.installed_in(root));
        model.fetch(root, |_| {}, |_| Ok(&b"abc"[..])).unwrap();
        assert!(model.installed_in(root));
        for name in model.files {
            let file = root.join(model.archive).join(name);
            fs::remove_file(&file).unwrap();
            assert!(!model.installed_in(root));
            fs::write(file, b"abc").unwrap();
        }
    }

    #[test]
    fn retry_cleans_abandoned_staging_but_leaves_active_download_alone() {
        let root = tempfile::tempdir().unwrap();
        let root = root.path();
        let model = &ALL[0];
        let abandoned = root.join(format!("{}.partial-abandoned", model.archive));
        fs::create_dir(&abandoned).unwrap();
        fs::write(abandoned.join("encoder.int8.onnx"), b"partial").unwrap();
        let mut started = false;
        let result = model.fetch(
            root,
            |_| {},
            |_| {
                started = true;
                assert!(!abandoned.exists());
                fn unexpected(_: &str) -> io::Result<io::Empty> {
                    panic!("another download started")
                }
                let second = model.fetch(root, |_| {}, unexpected);
                assert!(second.is_err());
                assert!(fs::read_dir(root).unwrap().flatten().any(|e| e.path().is_dir()));
                Ok(&b"bad"[..])
            },
        );
        assert!(started && result.is_err());
        assert!(!model.installed_in(root));
    }

    #[test]
    fn missing_or_empty_model_files_are_not_installed() {
        let root = tempfile::tempdir().unwrap();
        for model in &ALL {
            let home = root.path().join(model.archive);
            fs::create_dir(&home).unwrap();
            for name in model.files {
                fs::write(home.join(name), []).unwrap();
            }
            assert!(!model.installed_in(root.path()));
        }
    }
}
