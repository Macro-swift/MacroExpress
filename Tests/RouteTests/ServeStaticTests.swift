//
//  ServeStaticTests.swift
//  MacroExpress
//
//  Created by Helge Hess.
//  Copyright (C) 2026 ZeeZide GmbH. All rights reserved.
//

import XCTest
import MacroTestUtilities
import enum  MacroCore.OSModule
import class http.IncomingMessage
import enum  NIOHTTP1.HTTPMethod
import enum  NIOHTTP1.HTTPResponseStatus
import fs
@testable import connect

final class ServeStaticTests: XCTestCase, @unchecked Sendable {

  private static let dirs = [ "sub", "evil.com", "a b", "ü%" ]

  private var rootDir   = ""
  private var publicDir = ""

  override func setUpWithError() throws {
    rootDir   = try mkdtempSync(path.join(OSModule.tmpdir(), "ServeStatic-"))
    publicDir = path.join(rootDir, "public")
    try mkdirSync(publicDir)
    try writeFileSync(path.join(rootDir,   "secret.txt"), "SECRET")
    try writeFileSync(path.join(publicDir, "hello.txt"),  "HELLO")
    for dir in Self.dirs { try mkdirSync(path.join(publicDir, dir)) }
    try writeFileSync(path.join(publicDir, "sub", "index.html"), "INDEX")
    #if !os(Windows)
      try writeFileSync(path.join(publicDir, "a\\b.txt"), "BACKSLASH")
    #endif
  }

  override func tearDownWithError() throws {
    guard !rootDir.isEmpty else { return }
    try? unlinkSync(path.join(publicDir, "sub", "index.html"))
    try? unlinkSync(path.join(publicDir, "a\\b.txt"))
    for dir in Self.dirs { try? rmdirSync(path.join(publicDir, dir)) }
    try? unlinkSync(path.join(publicDir, "hello.txt"))
    try? rmdirSync (publicDir)
    try? unlinkSync(path.join(rootDir, "secret.txt"))
    try? rmdirSync (rootDir)
  }

  func testServesFileInRoot() {
    let r = run("/hello.txt")
    XCTAssertFalse(r.nextCalled)
    XCTAssertEqual(r.status, .ok)
    XCTAssertEqual(r.body,   "HELLO")
  }

  func testRejectsPercentEncodedDotDot() {
    let r = run("/%2e%2e/secret.txt")
    XCTAssertTrue(r.nextCalled, "traversal must fall through")
    XCTAssertNil (r.status)
  }

  func testRejectsMixedCasePercentEncodedDotDot() {
    let r = run("/%2E%2e/%2e./secret.txt")
    XCTAssertTrue(r.nextCalled)
    XCTAssertNil (r.status)
  }

  func testRejectsEncodedSlashTraversal() {
    let r = run("/..%2fsecret.txt")
    XCTAssertTrue(r.nextCalled)
    XCTAssertNil (r.status)
  }

  func testRejectsLiteralDotDot() {
    let r = run("/../secret.txt")
    XCTAssertTrue(r.nextCalled)
    XCTAssertNil (r.status)
  }

  func testDoesNotDoubleDecode() {
    // `%252e%252e` decodes to the literal name `%2e%2e`, which doesn't exist.
    let r = run("/%252e%252e/secret.txt")
    XCTAssertTrue(r.nextCalled)
    XCTAssertNil (r.status)
  }


  func testRejectsEncodedBackslashTraversal() {
    let r = run("/..%5csecret.txt")
    XCTAssertTrue(r.nextCalled)
    XCTAssertNil (r.status)
  }

  func testRejectsBackslashTraversal() {
    let r = run("/..\\secret.txt")
    XCTAssertTrue(r.nextCalled)
    XCTAssertNil (r.status)
  }

  #if !os(Windows)
  func testBackslashIsAFilenameCharOnPOSIX() {
    let r = run("/a%5cb.txt")
    XCTAssertEqual(r.status, .ok)
    XCTAssertEqual(r.body,   "BACKSLASH")
  }
  #endif


  // MARK: - Directories

  func testServesIndexFile() {
    let r = run("/sub/")
    XCTAssertFalse(r.nextCalled)
    XCTAssertEqual(r.status, .ok)
    XCTAssertEqual(r.body,   "INDEX")
  }

  func testServesIndexFileWithQuery() {
    let r = run("/sub/?a=1")
    XCTAssertEqual(r.status, .ok)
    XCTAssertEqual(r.body,   "INDEX")
  }


  func testDirectoryRedirectIsRelative() {
    let r = run("/sub")
    XCTAssertEqual(r.status,   .permanentRedirect)
    XCTAssertEqual(r.location, "./sub/")
  }

  func testDirectoryRedirectKeepsQuery() {
    let r = run("/sub?a=1&b=%20")
    XCTAssertEqual(r.status,   .permanentRedirect)
    XCTAssertEqual(r.location, "./sub/?a=1&b=%20")
  }

  func testDirectoryRedirectIsNotAnOpenRedirect() {
    // Used to produce `Location: //evil.com/`, i.e. a different host.
    let r = run("/%2fevil.com")
    XCTAssertEqual(r.status,   .permanentRedirect)
    XCTAssertEqual(r.location, "./evil.com/")
  }

  func testDirectoryRedirectEncodesSegment() {
    let r = run("/a%20b")
    XCTAssertEqual(r.status,   .permanentRedirect)
    XCTAssertEqual(r.location, "./a%20b/")
  }

  func testDirectoryRedirectEncodesUTF8AndPercent() {
    let r = run("/%C3%BC%25")
    XCTAssertEqual(r.status,   .permanentRedirect)
    XCTAssertEqual(r.location, "./%C3%BC%25/")
  }


  // MARK: - Helpers
  
  private func run(_ url: String) -> ( nextCalled : Bool,
                                       status     : HTTPResponseStatus?,
                                       body       : String, location: String? )
  {
    let mw  = serveStatic(publicDir)
    let req = IncomingMessage(method: .GET, url: url)
    let res = TestServerResponse()

    let done = expectation(description: "served \(url)")
    done.assertForOverFulfill = false
    _ = res.onceFinish { done.fulfill() }

    var nextCalled = false // only read after the `wait`
    do {
      try mw(req, res) { ( _ : Any... ) in
        nextCalled = true
        done.fulfill()
      }
    }
    catch {
      XCTFail("middleware threw: \(error)")
      done.fulfill()
    }
    wait(for: [ done ], timeout: 10)

    let status = res.headersSent ? res.status : nil
    let body   = (try? res.writtenContent.toString()) ?? ""
    return ( nextCalled, status, body, res.getHeader("Location") as? String )
  }
}
