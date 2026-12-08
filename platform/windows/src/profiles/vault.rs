use anyhow::Result;

#[cfg(windows)]
fn crypt(bytes: &[u8], entropy: &[u8], encrypt: bool) -> Result<Vec<u8>> {
    use anyhow::{ensure, Context};
    use std::{ptr, slice};
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::Cryptography::{
            CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
        },
    };
    fn input(bytes: &[u8]) -> Result<CRYPT_INTEGER_BLOB> {
        Ok(CRYPT_INTEGER_BLOB {
            cbData: bytes.len().try_into()?,
            pbData: bytes.as_ptr().cast_mut(),
        })
    }
    let input_bytes = input(bytes)?;
    let additional = input(entropy)?;
    let mut output = CRYPT_INTEGER_BLOB::default();
    // DPAPI only reads these two input buffers. Its output belongs to the caller
    // on success and is released with LocalFree. Omitting LOCAL_MACHINE binds it to this user.
    let success = unsafe {
        if encrypt {
            CryptProtectData(
                &input_bytes,
                ptr::null(),
                &additional,
                ptr::null(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        } else {
            CryptUnprotectData(
                &input_bytes,
                ptr::null_mut(),
                &additional,
                ptr::null(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        }
    };
    if success == 0 {
        return Err(std::io::Error::last_os_error()).context("Windows 凭据保护失败");
    }
    ensure!(!output.pbData.is_null(), "Windows 凭据保护返回空结果");
    unsafe {
        let result = slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        if !encrypt {
            for index in 0..output.cbData as usize {
                output.pbData.add(index).write_volatile(0);
            }
        }
        LocalFree(output.pbData.cast());
        Ok(result)
    }
}

#[cfg(not(windows))]
fn crypt(_: &[u8], _: &[u8], _: bool) -> Result<Vec<u8>> {
    anyhow::bail!("保存密码需要 Windows 用户凭据保护")
}

pub(super) fn protect(bytes: &[u8], entropy: &[u8]) -> Result<Vec<u8>> {
    crypt(bytes, entropy, true)
}

pub(super) fn unprotect(bytes: &[u8], entropy: &[u8]) -> Result<Vec<u8>> {
    crypt(bytes, entropy, false)
}
