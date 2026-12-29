//! Speech models that run on this computer. Nothing is sent anywhere; the only network
//! use is the download the user asks for, checked against a fixed hash.

use sha2::{Digest, Sha256};
use sherpa_onnx::{OfflineRecognizerConfig, OfflineTransducerModelConfig};
use std::{
    fs::{self, File},
    io::{self, BufReader, Read, Write},
    path::{Path, PathBuf},
};

const RELEASES: &str = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models";

#[derive(Debug, PartialEq)]
enum Kind {
    Parakeet,
    Moonshine,
}

#[derive(Debug, PartialEq)]
pub struct Model {
    pub id: &'static str,
    pub name: &'static str,
    pub about: &'static str,
    kind: Kind,
    archive: &'static str,
    sha256: &'static str,
    pub megabytes: u64,
    files: &'static [&'static str],
}

pub const ALL: [Model; 2] = [
    Model {
        id: "parakeet-v3",
        name: "Parakeet v3",
        about: "25 European languages. By NVIDIA, CC BY 4.0.",
        kind: Kind::Parakeet,
        archive: "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8",
        sha256: "a2bc508667e1016024d4a335627c1f3d866a0b9e70a2279fed299b18e756e3d1",
        megabytes: 488,
        files: &["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"],
    },
    Model {
        id: "moonshine-tiny",
        name: "Moonshine Tiny",
        about: "English only, for older computers. By Useful Sensors, MIT.",
        kind: Kind::Moonshine,
        archive: "sherpa-onnx-moonshine-tiny-en-int8",
        sha256: "d5fe6ec4334fef36255b2a4010412cad4c007e33103fec62fb5d17cad88086f2",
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
        self.files.iter().all(|f| root.join(self.archive).join(f).is_file())
    }

    pub(crate) fn config(&self) -> OfflineRecognizerConfig {
        let file = |i: usize| {
            Some(folder().join(self.archive).join(self.files[i]).to_string_lossy().into_owned())
        };
        let mut config = OfflineRecognizerConfig::default();
        let model = &mut config.model_config;
        match self.kind {
            Kind::Parakeet => {
                model.transducer = OfflineTransducerModelConfig {
                    encoder: file(0),
                    decoder: file(1),
                    joiner: file(2),
                };
                model.model_type = Some("nemo_transducer".into());
            }
            Kind::Moonshine => {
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
        // Unpacked beside the others and moved in whole, so a stopped download is never used.
        let work = root.join(format!("{}.partial", self.archive));
        if work.exists() {
            fs::remove_dir_all(&work)?;
        }
        fs::create_dir(&work)?;
        let packed = work.join("archive.tar.bz2");

        let url = format!("{RELEASES}/{}.tar.bz2", self.archive);
        let mut body = get(&url)?;
        let (mut file, mut hash) = (File::create(&packed)?, Sha256::new());
        let (mut buffer, mut done) = (vec![0; 1 << 16], 0);
        loop {
            let count = body.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            file.write_all(&buffer[..count])?;
            hash.update(&buffer[..count]);
            done += count as u64;
            progress((done as f32 / (self.megabytes * 1_000_000) as f32).min(1.0));
        }
        let hash: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
        if hash != self.sha256 {
            fs::remove_dir_all(&work)?;
            return Err(io::Error::other("the file isn't the one expected"));
        }
        tar::Archive::new(bzip2::read::BzDecoder::new(BufReader::new(File::open(&packed)?)))
            .unpack(&work)?;
        let home = root.join(self.archive);
        if home.exists() {
            fs::remove_dir_all(&home)?;
        }
        fs::rename(work.join(self.archive), home)?;
        fs::remove_dir_all(&work)
    }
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
