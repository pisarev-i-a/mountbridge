// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Development image access cannot open devices or follow a final symlink.
final class NTFSImage {
    let fd:Int32
    let size:UInt64
    private let stamp:stat
    init(path:String)throws {
        let handle=open(path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard handle>=0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
        var st=stat()
        guard fstat(handle,&st)==0,(st.st_mode & S_IFMT)==S_IFREG,st.st_size>=512 else {close(handle);throw NTFSReadError.unsupported("требуется обычный файл образа, не устройство")}
        fd=handle;size=UInt64(st.st_size);stamp=st
    }
    deinit {close(fd)}
    func read(_ offset:UInt64,_ length:Int)throws->Data {
        guard offset<=size,length>=0,length<=4*1024*1024,UInt64(length)<=size-offset else {throw NTFSReadError.corrupt("границы файла образа")}
        var st=stat()
        guard fstat(fd,&st)==0,st.st_size==stamp.st_size,st.st_mtimespec.tv_sec==stamp.st_mtimespec.tv_sec,st.st_mtimespec.tv_nsec==stamp.st_mtimespec.tv_nsec,st.st_ctimespec.tv_sec==stamp.st_ctimespec.tv_sec,st.st_ctimespec.tv_nsec==stamp.st_ctimespec.tv_nsec else {throw NTFSReadError.stale}
        var data=Data(count:length)
        try data.withUnsafeMutableBytes { buffer in
            var got=0
            while got<length {
                let n=pread(fd,buffer.baseAddress!.advanced(by:got),length-got,off_t(offset)+off_t(got))
                if n<0 && errno==EINTR {continue}
                guard n>0 else {throw NTFSReadError.io};got+=n
            }
        }
        return data
    }
    func reader()throws->NTFSReader {try .init(size:size,read:{[self] in try read($0,$1)})}
}

/// Creates a new ordinary output file; never overwrites an existing destination.
/// Caller supplies an explicit destination. A failed extraction retains a .partial file.
func ntfsExtract(_ reader:NTFSReader,reference:UInt64,to path:String)throws {
    let info=try reader.info(reference)
    guard !info.directory else {throw NTFSReadError.unsupported("экспорт каталога")}
    let partial=path+".partial-"+UUID().uuidString
    let fd=open(partial,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
    guard fd>=0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
    defer {close(fd)}
    var offset:UInt64=0
    while offset<info.size {
        let data=try reader.readFile(reference,offset:offset,length:Int(min(1024*1024,info.size-offset)))
        guard !data.isEmpty else {throw NTFSReadError.io}
        try data.withUnsafeBytes { b in
            var written=0
            while written<b.count {
                let n=write(fd,b.baseAddress!.advanced(by:written),b.count-written)
                if n<0 && errno==EINTR {continue}
                guard n>0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)};written+=n
            }
        }
        offset+=UInt64(data.count)
    }
    guard fsync(fd)==0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
    // Atomic exclusive rename closes the output-exists race, including symlinks.
    guard renamex_np(partial,path,UInt32(RENAME_EXCL))==0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
}
