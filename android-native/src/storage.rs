use std::{
    fs::{self, File},
    io::{self, Read, Seek},
    path::Path,
};

use ezshare_nearby::receiver::copy_name;
use tempfile::NamedTempFile;

pub fn restore(source: &Path, destination: &Path, marker: &Path) -> io::Result<()> {
    if marker.try_exists()? {
        return Ok(());
    }
    if source.is_dir() {
        copy_tree(source, destination)?;
    }
    File::create(marker)?;
    Ok(())
}

fn copy_tree(source: &Path, destination: &Path) -> io::Result<()> {
    fs::create_dir_all(destination)?;
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        if kind.is_dir() {
            copy_tree(&entry.path(), &destination.join(entry.file_name()))?;
        } else if kind.is_file() {
            restore_file(
                &entry.path(),
                destination,
                &entry.file_name().to_string_lossy(),
            )?;
        }
    }
    Ok(())
}

fn restore_file(source: &Path, destination: &Path, name: &str) -> io::Result<()> {
    let mut input = File::open(source)?;
    let mut copy = None;
    for number in 1.. {
        let name = if number == 1 {
            name.to_owned()
        } else {
            copy_name(name, number)
        };
        let target = destination.join(name);
        match fs::symlink_metadata(&target) {
            Ok(metadata) => {
                if metadata.is_file() && same_contents(&mut input, File::open(&target)?)? {
                    return Ok(());
                }
                continue;
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let staged = match copy.take() {
            Some(staged) => staged,
            None => {
                let mut staged = NamedTempFile::new_in(destination)?;
                input.rewind()?;
                io::copy(&mut input, &mut staged)?;
                staged.as_file().sync_all()?;
                staged
            }
        };
        match staged.persist_noclobber(&target) {
            Ok(_) => return Ok(()),
            Err(error) if error.error.kind() == io::ErrorKind::AlreadyExists => {
                copy = Some(error.file);
            }
            Err(error) => return Err(error.error),
        }
    }
    unreachable!()
}

fn same_contents(left: &mut File, mut right: File) -> io::Result<bool> {
    let mut remaining = left.metadata()?.len();
    if remaining != right.metadata()?.len() {
        return Ok(false);
    }
    left.rewind()?;
    let mut a = [0; 8192];
    let mut b = [0; 8192];
    while remaining > 0 {
        let chunk = remaining.min(a.len() as u64) as usize;
        left.read_exact(&mut a[..chunk])?;
        right.read_exact(&mut b[..chunk])?;
        if a[..chunk] != b[..chunk] {
            return Ok(false);
        }
        remaining -= chunk as u64;
    }
    Ok(true)
}
