//
//  ServeStatic.swift
//  Noze.io / MacroExpress
//
//  Created by Helge Heß on 08/05/16.
//  Copyright © 2016-2026 ZeeZide GmbH. All rights reserved.
//

import enum MacroCore.process
import fs
import http // querystring
import mime
import xsys

/// Specify file permissions for `serveStatic`
public enum ServeFilePermission {
  
  /// Allow access to the file.
  case allow
  
  /// Deny access to the file, will usually do a 404 (not a 403)
  case deny
  
  /// Ignore a file, i.e. behave as if it didn't exist
  case ignore
}

/**
 * Specifies the supported processing of index-files.
 *
 * If the local path targetted by serveStatic is a directory,
 * serveStatic will check for index-files as specified by
 * this behaviour.
 */
public enum IndexBehaviour {
  
  /// Don't do any index-file processing.
  case none
  
  /// Support a single index-file with the specified name (e.g. index.html)
  case indexFile (String)
  
  /// Support a set of index files.
  case indexFiles([ String ])
  
  @inlinable
  public init() {
    self = .indexFile("index.html")
  }
}

/// Options supported by `serveStatic`.
public struct ServeStaticOptions {
  
  public let dotfiles      = ServeFilePermission.allow
  public let etag          = false
  public let extensions    : [ String ]? = nil
  public let index         = IndexBehaviour()
  public let lastModified  = true
  public let redirect      = true
  public let `fallthrough` = true
 
  public init() {} // otherwise init is private
}

public enum ServeStaticError: Swift.Error {
  case couldNotConstructIndexPath
  case couldNotParseURL
  case fileMissing        (String)
  case indexFileIsNotAFile(String)
  case pathIsNotAFile     (String)
}

/**
 * Serve static files, designed after:
 *
 *   https://github.com/expressjs/serve-static
 *
 * Example:
 * ```swift
 * app.use(serveStatic(__dirname() + "/public"))
 * ```
 */
public func serveStatic(_       p : String             = process.cwd(),
                        options o : ServeStaticOptions = ServeStaticOptions())
            -> Middleware
{
  // Note: 'static' is a reserved word ...
  // TODO: wrapped request with originalUrl, baseUrl etc
  let basePath : String = {
    let resolved = path.resolve(p)
    return resolved.isEmpty ? "/" : resolved
  }()

  // options
  let options = ServeStaticOptions()
  
  // middleware
  return { req, res, next in
    // we only want HEAD + GET, TBD: OPTIONS?
    guard req.method == "HEAD" || req.method == "GET" else {
      if o.fallthrough { return next() }
      res.writeHead(.methodNotAllowed)
      res.end()
      return
    }
    
    // split the URL, `req.url` is just the path and query (origin-form)
    let rawPath  = req.url.prefix { $0 != "?" && $0 != "#" }
    let rawQuery = req.url.dropFirst(rawPath.count)    .hasPrefix("?")
                 ? req.url.dropFirst(rawPath.count + 1).prefix { $0 != "#" }
                 : nil
    guard rawPath.hasPrefix("/") else {
      if o.fallthrough { return next() }
      return next(ServeStaticError.couldNotParseURL)
    }
    let rqPath = querystring.unescape(rawPath)

    // Reject traversal attempts. This must run on the *decoded* path, so that
    // `%2e%2e` is caught as well.
    // On Windows backslashes are separators too.
    let segments = rqPath.split { $0.asciiValue.map(isPathSeparator) ?? false }
    guard !segments.contains(where: isForbiddenSegment),
          !rqPath.contains("\0") else
    {
      if o.fallthrough { return next() }
      res.writeHead(.forbidden)
      res.end()
      return
    }

    // Use the decoded path as a literal file path, it must never be decoded
    // a second time (e.g. `%252e%252e`).
    let relPath = segments.joined(separator: "/")
    let fsPath  = relPath.isEmpty ? basePath : path.join(basePath, relPath)

    // The result must still be inside the root.
    let normalizedPath = path.normalize(fsPath)
    guard isInside(normalizedPath, root: basePath) else {
      if o.fallthrough { return next() }
      res.writeHead(.forbidden)
      res.end()
      return
    }

    
    // dotfiles
    
    if path.basename(fsPath).hasPrefix(".") {
      switch options.dotfiles {
        case .allow:  break
        case .ignore: next(); return
        case .deny:
          res.writeHead(404)
          res.end()
          return
      }
    }
    
    // FIXME: Use NIO sendfile
    
    // stat
    fs.stat(fsPath) { err, stat in
      guard let lStat = stat, err == nil else {
        if o.fallthrough { return next() }
        res.writeHead(.notFound)
        res.end()
        return
      }
      
      // directory
      
      if lStat.isDirectory() {
        if options.redirect && !rqPath.hasSuffix("/") {
          // Redirect relative to the current URL, using the last segment
          // only. That keeps a mount prefix (`req.url` has it stripped) and
          // can never produce `//host` or `/\host` (open redirect).
          // The `./` avoids `a:b/` being parsed as a scheme.
          let last     = segments.last.map(querystring.escape) ?? ""
          var location = "./" + last + "/"
          if let query = rawQuery { location += "?" + query }
          res.writeHead(.permanentRedirect,
                        headers: [ "Location": location ])
          res.end()
          return
        }
        
        switch options.index {
          case .indexFile(let filename):
            let indexPath = path.join(fsPath, filename)
            fs.stat(indexPath) { err, stat in // TODO: reuse closure
              guard let lStat = stat, err == nil else {
                if o.fallthrough { return next() }
                res.writeHead(.notFound)
                res.end()
                return
              }
              guard lStat.isFile() else {
                return next(ServeStaticError.indexFileIsNotAFile(indexPath))
              }

              if res.headers["Content-Type"].isEmpty,
                 let type = mime.lookup(indexPath)
              {
                res.setHeader("Content-Type", type)
              }
              res.setHeader("Content-Length", lStat.size)
              
              // TODO: content-type?
              res.writeHead(200)
              if req.method == "HEAD" { res.end() }
              else { _ = fs.createReadStream(indexPath).pipe(res) }
            }
            return
          
          default: // TODO: implement multi-option
            res.writeHead(404)
            res.end()
            return
        }
      }
      
      
      // regular file
      
      guard lStat.isFile() else {
        return next(ServeStaticError.pathIsNotAFile(fsPath))
      }

      if res.headers["Content-Type"].isEmpty, let type = mime.lookup(fsPath) {
        res.setHeader("Content-Type", type)
      }
      res.setHeader("Content-Length", lStat.size)

      res.writeHead(200)
      if req.method == "HEAD" { res.end() }
      else {
        _ = fs.createReadStream(fsPath).pipe(res)
      }
    }
  }
}

/// Whether a (decoded) URL path segment may not be used to build a file path.
private func isForbiddenSegment(_ segment: Substring) -> Bool {
  if segment == ".." { return true }
  #if os(Windows)
    // Drive letters (`C:`) and alternate data streams (`file::$DATA`).
    if segment.contains(":") { return true }
  #endif
  return false
}

/// Whether the normalized `candidate` is `root` itself or below it.
private func isInside(_ candidate: String, root: String) -> Bool {
  let c = candidate.utf8, r = root.utf8
  guard c.starts(with: r) else { return false }
  if c.count == r.count { return true }
  if let last = r.last, isPathSeparator(last) { return true }
  return isPathSeparator(c[c.index(c.startIndex, offsetBy: r.count)])
}

/// `/`, and on Windows also `\`. On POSIX `\` is a regular filename char.
@inline(__always)
private func isPathSeparator(_ c: UInt8) -> Bool {
  #if os(Windows)
    return c == UInt8(ascii: "/") || c == UInt8(ascii: "\\")
  #else
    return c == UInt8(ascii: "/")
  #endif
}
