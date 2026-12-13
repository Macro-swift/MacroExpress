import XCTest
import MacroCore
import MacroTestUtilities
import connect
import express
import http

final class QueryParsingTests: XCTestCase, @unchecked Sendable {

  override class func setUp() {
    super.setUp()
    disableAtExitHandler()
  }

  func testScalarsAreDecodedAndRepeatedKeysCombine() {
    let values = qs.parse("text=first&text=one+two%2Bthree&empty=&present")
    XCTAssertEqual(values["text"]    as? [ String ], ["first", "one two+three"])
    XCTAssertEqual(values["empty"]   as? String, "")
    XCTAssertEqual(values["present"] as? String, "")
  }

  func testCheckboxesOfAnHTMLForm() {
    let values = qs
      .parse("plaetze=bis+10&zeit=Vorm&zeit=Mittag&zeit=Abend&telefon=%2B49+1")
    XCTAssertEqual(values["zeit"] as? [ String ], [ "Vorm", "Mittag", "Abend" ])
    XCTAssertEqual(values["plaetze"] as? String, "bis 10")
    XCTAssertEqual(values["telefon"] as? String, "+49 1")
  }

  func testDuplicatesFirstAndLast() {
    let query = "text=first&text=middle&text=last&single=one"
    
    let last = qs.parse(query, duplicates: .last)
    XCTAssertEqual(last as? [String:String], ["text": "last", "single": "one"])
    
    let first = qs.parse(query, duplicates: .first)
    XCTAssertEqual(first as? [String:String], ["text":"first", "single":"one"])
  }

  func testRepeatedNestedLeavesCombine() throws {
    let values = qs.parse("user[tag]=a&user[tag]=b&rows[0]=x&rows[0]=y")
    let user   = try XCTUnwrap(values["user"] as? [ String : Any ])
    XCTAssertEqual(user["tag"] as? [ String ], [ "a", "b" ])
    // explicit index => one slot
    XCTAssertEqual(values["rows"] as? [ String ], [ "y" ])
  }

  func testParameterLimitBoundsCombinedValues() {
    let query  = Array(repeating: "a=1", count: 50).joined(separator: "&")
    let values = qs.parse(query, parameterLimit: 10)
    XCTAssertEqual((values["a"] as? [ String ])?.count, 10)
  }

  func testNestedObjectsAndSparseArraysKeepExistingShape() throws {
    let values = qs.parse(
        "object[child][value]=a&rows[][value]=b&rows[][value]=c"
      + "&sparse[1]=old&sparse[3]=last&sparse[1]=new&sparse[]=appended",
      arrayLimit: 3
    )
    let nested = values["object"] as? [ String : [ String : String ] ]
    XCTAssertEqual(nested?["child"], [ "value": "a" ])
    
    let rows = values["rows"] as? [ [ String : String ] ]
    XCTAssertEqual(rows, [ [ "value": "b" ], [ "value": "c" ] ])
    
    let sparse = try XCTUnwrap(values["sparse"] as? [ Any ])
    XCTAssertEqual(sparse.map { $0 as? String },
                   [ nil, "new", nil, "last", "appended" ])
  }

  func testMalformedPairsLeaveNoPartialValues() {
    let query = "items[4][name]=ignored&object[child][unfinished=ignored"
              + "&object[leaf]suffix=ignored&[missing]=ignored&ok=yes"
    let values = qs.parse(query, arrayLimit: 3)
    XCTAssertEqual(values as? [ String : String ], [ "ok": "yes" ])
  }

  func testIndexedArrayBoundsAreCheckedBeforeSizing() throws {
    let values = qs.parse("outside[21]=ignored&inside[20]=accepted")
    XCTAssertNil(values["outside"])
    
    let inside = try XCTUnwrap(values["inside"] as? [ Any ])
    XCTAssertEqual(inside.count, 21)
    XCTAssertEqual(inside.last as? String, "accepted")

    let maximum  = String(Int.max)
    let overflow = maximum + "0"
    let form     = "maximum[\(maximum)]=ignored&overflow[\(overflow)]=ignored"
                 + "&ok=yes"
    let bounded = qs.parse(form, arrayLimit: Int.max)
    XCTAssertEqual(bounded as? [ String : String ], [ "ok": "yes" ])
  }

  static let multipleTypes =
      "scalar=first&scalar[]=second&scalar=last"
    + "&array[]=first&array=second&array[name]=ignored&array[]=last"
    + "&object[name]=kept&object[]=ignored&object[other]=also-kept"
    + "&rows[0][name]=kept&rows[0]=ignored&rows[0][other]=also-kept"

  func testConflictingShapesCombineScalarsAndKeepObjects() {
    let values = qs.parse(Self.multipleTypes)
    XCTAssertEqual(values["scalar"] as? [ String ],
                   [ "first", "second", "last" ])
    XCTAssertEqual(values["array"] as? [ String ],
                   [ "first", "second", "last" ])
    
    let expected = [ "name": "kept", "other": "also-kept" ]
    XCTAssertEqual(values["object"] as? [ String : String ],     expected)
    XCTAssertEqual(values["rows"] as? [ [ String : String ] ], [ expected ])
  }

  func testConflictingShapesKeepTheFirstShapeWithDuplicatesLast() {
    let values = qs.parse(Self.multipleTypes, duplicates: .last)
    XCTAssertEqual(values["scalar"] as? String,     "last")
    XCTAssertEqual(values["array"]  as? [ String ], [ "first", "last" ])
    
    let expected = [ "name": "kept", "other": "also-kept" ]
    XCTAssertEqual(values["object"] as? [ String : String ], expected)
    XCTAssertEqual(values["rows"] as? [ [ String : String ] ], [ expected ])
  }

  func testMountedQueryAndParamReadTheSameValues() throws {
    let route   = Route()
    let handled = expectation(description: "query route ran")
    
    route.get("/read/:kind") { req, _, _ in
      XCTAssertEqual(req.query["value"] as? [ String ], [ "first", "more" ])
      XCTAssertEqual(req.param("value") as? [ String ], [ "first", "more" ])
      XCTAssertEqual(req.query["kind"]  as? String,     "query")
      XCTAssertEqual(req.param("kind")  as? String,     "route")
      XCTAssertEqual(req.param("tags")  as? [ String ], [ "a", "b" ])
      handled.fulfill()
    }
    let url = "/read/route?value=first&value[]=more&kind=query"
            + "&tags%5B%5D=a&tags%5B%5D=b"
    let req = IncomingMessage(url: url)
    try route.handle(request: req, response: TestServerResponse()) { _ in
      XCTFail("Request unexpectedly fell through")
    }
    
    wait(for: [ handled ], timeout: 3)
  }

  func testMountedDefaultFormParserKeepsScalarAndArrayValues() {
    let route   = Route()
    let handled = expectation(description: "form route ran")
    
    route.use(bodyParser.urlencoded())
    route.post("/form") { req, _, _ in
      guard case .urlEncoded(let values) = req.body else {
        XCTFail("Expected parsed form")
        handled.fulfill()
        return
      }
      
      XCTAssertEqual(values["value"]    as? String, "body+value")
      XCTAssertEqual(req.param("value") as? String, "body+value")
      XCTAssertEqual(values["tags"]     as? [ String ], [ "a", "b" ])
      XCTAssertEqual(values["boxes"]    as? [ String ], [ "one two", "three" ])
      XCTAssertNil(values["discarded"])
      handled.fulfill()
    }
    
    let req = IncomingMessage(
      method: .POST, url: "/form?value=query",
      headers: [ "Content-Type": "application/x-www-form-urlencoded" ]
    )
    let body = "value=body%2Bvalue&tags[]=a&tags[]=b"
             + "&boxes=one+two&boxes=three&discarded[23][name]=ignored"
    req.push(Buffer(body))
    req.push(nil)

    let res = TestServerResponse()
    MacroCore.shared.fallbackEventLoop().execute {
      do {
        try route.handle(request: req, response: res) { _ in
          XCTFail("Request unexpectedly fell through")
          handled.fulfill()
        }
      }
      catch {
        XCTFail("Request handling failed: \(error)")
        handled.fulfill()
      }
    }
    wait(for: [ handled ], timeout: 3)
  }

  func testMountedSimpleFormParserDecodesAnHTMLForm() {
    let route   = Route()
    let handled = expectation(description: "form route ran")
    
    route.use(bodyParser.urlencoded(options: .init(extended: false)))
    route.post("/form") { req, _, _ in
      guard case .urlEncoded(let values) = req.body else {
        XCTFail("Expected parsed form")
        handled.fulfill(); return
      }
      
      XCTAssertEqual(values["plaetze"] as? String, "bis 10")
      XCTAssertEqual(values["telefon"] as? String, "+49 391")
      XCTAssertEqual(values["zeit"]    as? [ String ], [ "Vormittag", "Abend" ])
      XCTAssertEqual(values["my key"]  as? String, "100%")
      handled.fulfill()
    }
    
    let req = IncomingMessage(
      method: .POST, url: "/form",
      headers: [ "Content-Type": "application/x-www-form-urlencoded" ]
    )
    req.push(
      "plaetze=bis+10&telefon=%2B49+391&zeit=Vormittag&zeit=Abend&my+key=100%")
    req.push(nil)

    let res = TestServerResponse()
    MacroCore.shared.fallbackEventLoop().execute {
      do {
        try route.handle(request: req, response: res) { _ in
          XCTFail("Request unexpectedly fell through")
          handled.fulfill()
        }
      }
      catch {
        XCTFail("Request handling failed: \(error)")
        handled.fulfill()
      }
    }
    wait(for: [ handled ], timeout: 3)
  }
}
