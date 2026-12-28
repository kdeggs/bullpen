import Darwin

/// What an error number from macOS means, as the end of a sentence.
func systemReason(_ code: Int32) -> String {
    switch code {
    case ENOSPC, EDQUOT: "the drive is full"
    case EACCES, EPERM: "Bullpen doesn't have permission"
    case EROFS: "the drive is read-only"
    case ENOENT, ENOTDIR: "it is missing"
    case EIO, ENXIO, ENODEV, ESTALE, ENOTCONN, EHOSTDOWN, ETIMEDOUT: "the drive isn't responding"
    case ENAMETOOLONG: "the name is too long"
    case EXDEV: "it is on another drive"
    default: String(cString: strerror(code)).lowercased()
    }
}
