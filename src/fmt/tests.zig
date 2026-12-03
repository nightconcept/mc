//! Golden tests for the native formatter: each case is input, a style and
//! the expected output (what clang-format 22 produces for it).

const std = @import("std");
const format = @import("format.zig");
const style_mod = @import("style.zig");
const yaml = @import("yaml.zig");

fn styleFrom(arena: std.mem.Allocator, flow: []const u8) !style_mod.Style {
    const node = try yaml.parseFlow(arena, flow);
    var s = style_mod.Style.preset(.llvm);
    if (node.get("BasedOnStyle")) |b| s = style_mod.Style.preset(style_mod.presetByName(b.scalar).?);
    var report: style_mod.Report = .{ .arena = arena };
    try style_mod.applyMap(&s, node, &report);
    return s;
}

fn expectFormat(flow: []const u8, input: []const u8, want: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try styleFrom(arena, flow);
    const out = try format.formatWithStyle(arena, input, "t.c", s, null);
    switch (out) {
        .unsafe => |u| {
            std.debug.print("unsafe at {d}\n", .{u.offset});
            return error.Unsafe;
        },
        .formatted => |f| try std.testing.expectEqualStrings(want, f.text),
    }
    // Formatting is idempotent.
    const again = try format.formatWithStyle(arena, want, "t.c", s, null);
    try std.testing.expectEqualStrings(want, again.formatted.text);
}

test "basic statements and blocks" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int main(void){int x=1;return x;}
        \\
    ,
        \\int main(void) {
        \\  int x = 1;
        \\  return x;
        \\}
        \\
    );
}

test "spacing and operators" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(int a,int*b){int c=a*b[0]+-a;c+=!a&&~a||a<<2;c=a?b[1]:c;c++;--c;return(c);}
        \\
    ,
        \\int f(int a, int *b) {
        \\  int c = a * b[0] + -a;
        \\  c += !a && ~a || a << 2;
        \\  c = a ? b[1] : c;
        \\  c++;
        \\  --c;
        \\  return (c);
        \\}
        \\
    );
}

test "pointers right" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\char* p,** q;
        \\const char* const s=0;
        \\void k(int(*cb)(int),char * s,const char* t);
        \\int *x = &y, z = a * b;
        \\
    ,
        \\char *p, **q;
        \\const char *const s = 0;
        \\void k(int (*cb)(int), char *s, const char *t);
        \\int *x = &y, z = a * b;
        \\
    );
}

test "pointers left" {
    try expectFormat("{BasedOnStyle: LLVM, PointerAlignment: Left}",
        \\char *p, **q;
        \\const char *const s = 0;
        \\void k(int (*cb)(int), char *s, const char *t);
        \\static int *f(void) { return (int *)g(); }
        \\
    ,
        \\char *p, **q;
        \\const char* const s = 0;
        \\void k(int (*cb)(int), char* s, const char* t);
        \\static int* f(void) { return (int*)g(); }
        \\
    );
}

test "casts and sizeof" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void){long x=(long)y+(unsigned long long)z;void*p=(void*)&x;int n=sizeof(int)*sizeof x;return (double)x;}
        \\
    ,
        \\void f(void) {
        \\  long x = (long)y + (unsigned long long)z;
        \\  void *p = (void *)&x;
        \\  int n = sizeof(int) * sizeof x;
        \\  return (double)x;
        \\}
        \\
    );
}

test "control statements" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(int a){if(a){a++;}else if(a>1){a--;}else{a=0;}
        \\while(a--);
        \\for(;;){}
        \\do{a++;}while(a<10);
        \\for(int i=0;i<a;i++)a+=i;
        \\}
        \\
    ,
        \\void f(int a) {
        \\  if (a) {
        \\    a++;
        \\  } else if (a > 1) {
        \\    a--;
        \\  } else {
        \\    a = 0;
        \\  }
        \\  while (a--)
        \\    ;
        \\  for (;;) {
        \\  }
        \\  do {
        \\    a++;
        \\  } while (a < 10);
        \\  for (int i = 0; i < a; i++)
        \\    a += i;
        \\}
        \\
    );
}

test "switch and labels" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(int a){switch(a){case 1:
        \\// c
        \\case 2:{a=3;break;}
        \\default:break;}
        \\label:
        \\return a;}
        \\
    ,
        \\int f(int a) {
        \\  switch (a) {
        \\  case 1:
        \\  // c
        \\  case 2: {
        \\    a = 3;
        \\    break;
        \\  }
        \\  default:
        \\    break;
        \\  }
        \\label:
        \\  return a;
        \\}
        \\
    );
}

test "switch indented cases" {
    try expectFormat("{BasedOnStyle: LLVM, IndentCaseLabels: true}",
        \\int f(int a){switch(a){case 1:a++;break;default:return 0;}return a;}
        \\
    ,
        \\int f(int a) {
        \\  switch (a) {
        \\    case 1:
        \\      a++;
        \\      break;
        \\    default:
        \\      return 0;
        \\  }
        \\  return a;
        \\}
        \\
    );
}

test "records and enums" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\struct point {int x;int y;};
        \\enum color {RED,GREEN,
        \\BLUE};
        \\enum t {A, B,};
        \\typedef struct {
        \\int a; // first
        \\  long bbbb;   // second
        \\} T;
        \\struct empty {
        \\};
        \\
    ,
        \\struct point {
        \\  int x;
        \\  int y;
        \\};
        \\enum color { RED, GREEN, BLUE };
        \\enum t {
        \\  A,
        \\  B,
        \\};
        \\typedef struct {
        \\  int a;     // first
        \\  long bbbb; // second
        \\} T;
        \\struct empty {};
        \\
    );
}

test "short functions all" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int g(void){return 1;}
        \\int h(void)
        \\{
        \\}
        \\int k(void){a();b();}
        \\
    ,
        \\int g(void) { return 1; }
        \\int h(void) {}
        \\int k(void) {
        \\  a();
        \\  b();
        \\}
        \\
    );
}

test "short functions inline" {
    try expectFormat("{BasedOnStyle: LLVM, AllowShortFunctionsOnASingleLine: Inline}",
        \\int g(void){return 1;}
        \\int h(void)
        \\{
        \\}
        \\
    ,
        \\int g(void) {
        \\  return 1;
        \\}
        \\int h(void) {}
        \\
    );
}

test "allman braces" {
    try expectFormat("{BasedOnStyle: LLVM, BreakBeforeBraces: Allman}",
        \\int f(int a){if(a){a++;}else{a--;}
        \\while(a){a--;}
        \\return a;}
        \\struct s{int x;};
        \\
    ,
        \\int f(int a)
        \\{
        \\  if (a)
        \\  {
        \\    a++;
        \\  }
        \\  else
        \\  {
        \\    a--;
        \\  }
        \\  while (a)
        \\  {
        \\    a--;
        \\  }
        \\  return a;
        \\}
        \\struct s
        \\{
        \\  int x;
        \\};
        \\
    );
}

test "google style" {
    try expectFormat("{BasedOnStyle: Google}",
        \\int f(int* a){if(a)return 1;
        \\while(*a)a++;
        \\switch(*a){case 1:break;}
        \\return 0; // done
        \\}
        \\
    ,
        \\int f(int* a) {
        \\  if (a) return 1;
        \\  while (*a) a++;
        \\  switch (*a) {
        \\    case 1:
        \\      break;
        \\  }
        \\  return 0;  // done
        \\}
        \\
    );
}

test "preprocessor" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#include<stdio.h>
        \\#  define   FOO(a,b)   ((a)+(b))
        \\#define BAR (1<<2)
        \\#if defined(A)&&B>1
        \\#endif
        \\#pragma   once
        \\#error  some   text
        \\
    ,
        \\#include <stdio.h>
        \\#define FOO(a, b) ((a) + (b))
        \\#define BAR (1 << 2)
        \\#if defined(A) && B > 1
        \\#endif
        \\#pragma once
        \\#error some   text
        \\
    );
}

test "macro alignment" {
    try expectFormat("{BasedOnStyle: LLVM, AlignConsecutiveMacros: Consecutive}",
        \\#define A 1
        \\#define LONGER_NAME 2
        \\#define F(x) (x)
        \\
        \\#define B 3
        \\
    ,
        \\#define A           1
        \\#define LONGER_NAME 2
        \\#define F(x)        (x)
        \\
        \\#define B 3
        \\
    );
}

test "trailing comment alignment" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int a; // one
        \\long bbbbbb; // two
        \\// own line
        \\int c;
        \\
        \\int d;  // three
        \\
    ,
        \\int a;       // one
        \\long bbbbbb; // two
        \\// own line
        \\int c;
        \\
        \\int d; // three
        \\
    );
}

test "comments" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\//foo
        \\///bar
        \\//-- x
        \\void f(void) {
        \\      /* block
        \\         comment
        \\       * star line */
        \\  int x = 1; /* a */ int y;
        \\}
        \\
    ,
        \\// foo
        \\/// bar
        \\//-- x
        \\void f(void) {
        \\  /* block
        \\     comment
        \\   * star line */
        \\  int x = 1; /* a */
        \\  int y;
        \\}
        \\
    );
}

test "empty lines" {
    try expectFormat("{BasedOnStyle: LLVM, MaxEmptyLinesToKeep: 1}",
        \\
        \\
        \\int a;
        \\
        \\
        \\
        \\void f(void) {
        \\
        \\  int b;
        \\
        \\}
        \\
        \\
        \\
    ,
        \\
        \\
        \\int a;
        \\
        \\void f(void) { int b; }
        \\
    );
}

test "empty lines google" {
    try expectFormat("{BasedOnStyle: Google}",
        \\void f(void) {
        \\
        \\  int b;
        \\}
        \\
    ,
        \\void f(void) { int b; }
        \\
    );
}

test "initializers" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int a[]={1,2,3};
        \\struct p q={.x=1,.y=2};
        \\int b[2][2]={{1,2},{3,4}};
        \\void f(void){g((struct p){1,2});}
        \\
    ,
        \\int a[] = {1, 2, 3};
        \\struct p q = {.x = 1, .y = 2};
        \\int b[2][2] = {{1, 2}, {3, 4}};
        \\void f(void) { g((struct p){1, 2}); }
        \\
    );
}

test "braced block style" {
    try expectFormat("{BasedOnStyle: LLVM, Cpp11BracedListStyle: false}",
        \\int a[]={1,2,3};
        \\int e[]={};
        \\
    ,
        \\int a[] = { 1, 2, 3 };
        \\int e[] = {};
        \\
    );
}

test "clang-format off" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int  a;
        \\// clang-format off
        \\int   b  =  1;
        \\// clang-format on
        \\int  c;
        \\
    ,
        \\int a;
        \\// clang-format off
        \\int   b  =  1;
        \\// clang-format on
        \\int c;
        \\
    );
}

test "tabs" {
    try expectFormat("{BasedOnStyle: LLVM, UseTab: ForIndentation, IndentWidth: 8, TabWidth: 8}", "void f(void){if(x){y();}}\n", "void f(void) {\n\tif (x) {\n\t\ty();\n\t}\n}\n");
}

test "space before parens always" {
    try expectFormat("{BasedOnStyle: LLVM, SpaceBeforeParens: Always}",
        \\void f(void){if(x)g(1);}
        \\
    ,
        \\void f (void) {
        \\  if (x)
        \\    g (1);
        \\}
        \\
    );
}

test "spaces in parens" {
    try expectFormat("{BasedOnStyle: LLVM, SpacesInParentheses: true}",
        \\void f(int a){if(a)g(a,(int)b);}
        \\
    ,
        \\void f( int a ) {
        \\  if ( a )
        \\    g( a, (int)b );
        \\}
        \\
    );
}

test "short if and loops" {
    try expectFormat("{BasedOnStyle: LLVM, AllowShortIfStatementsOnASingleLine: WithoutElse, AllowShortLoopsOnASingleLine: true}",
        \\void f(int a){if(a)
        \\return;
        \\if(a)a++;else a--;
        \\while(a)a--;
        \\}
        \\
    ,
        \\void f(int a) {
        \\  if (a) return;
        \\  if (a)
        \\    a++;
        \\  else
        \\    a--;
        \\  while (a) a--;
        \\}
        \\
    );
}

test "sort includes" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#include <stdio.h>
        \\#include "b.h"
        \\#include "a.h"
        \\
        \\#include <z.h>
        \\#include <a.h>
        \\int x;
        \\
    ,
        \\#include "a.h"
        \\#include "b.h"
        \\#include <stdio.h>
        \\
        \\#include <a.h>
        \\#include <z.h>
        \\int x;
        \\
    );
}

test "crlf" {
    try expectFormat("{BasedOnStyle: LLVM}", "int  a;\r\nint  b;\r\n", "int a;\r\nint b;\r\n");
}

test "line comment after header" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) // c
        \\{
        \\  if (x) // trailing
        \\    y++;
        \\}
        \\
    ,
        \\void f(void) // c
        \\{
        \\  if (x) // trailing
        \\    y++;
        \\}
        \\
    );
}

test "struct declarators" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\struct s {int a;} x, *y;
        \\typedef enum {A} E;
        \\union u {int i; float f;};
        \\
    ,
        \\struct s {
        \\  int a;
        \\} x, *y;
        \\typedef enum { A } E;
        \\union u {
        \\  int i;
        \\  float f;
        \\};
        \\
    );
}

test "labels and goto" {
    try expectFormat("{BasedOnStyle: LLVM, IndentGotoLabels: false}",
        \\void f(void){if(x){goto out;}
        \\out:
        \\return;}
        \\
    ,
        \\void f(void) {
        \\  if (x) {
        \\    goto out;
        \\  }
        \\out:
        \\  return;
        \\}
        \\
    );
}

test "multi-line macro bodies, escaped newlines right" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#define SWAP(a, b) \
        \\  do { \
        \\    int t = a; \
        \\  a = b; b = t; \
        \\  } while (0)
        \\int x;
        \\
    ,
        \\#define SWAP(a, b)                                                             \
        \\  do {                                                                         \
        \\    int t = a;                                                                 \
        \\    a = b;                                                                     \
        \\    b = t;                                                                     \
        \\  } while (0)
        \\int x;
        \\
    );
}

test "escaped newlines left" {
    try expectFormat("{BasedOnStyle: LLVM, AlignEscapedNewlines: Left}",
        \\#define SWAP(a, b) \
        \\  do { \
        \\    int t = a; \
        \\  a = b; b = t; \
        \\  } while (0)
        \\#define ONE(x) \
        \\  f(x)
        \\
    ,
        \\#define SWAP(a, b) \
        \\  do {             \
        \\    int t = a;     \
        \\    a = b;         \
        \\    b = t;         \
        \\  } while (0)
        \\#define ONE(x) f(x)
        \\
    );
}

test "escaped newlines dont align" {
    try expectFormat("{BasedOnStyle: LLVM, AlignEscapedNewlines: DontAlign}",
        \\#define SWAP(a, b) \
        \\  do { \
        \\    int t = a; \
        \\  a = b; b = t; \
        \\  } while (0)
        \\
    ,
        \\#define SWAP(a, b) \
        \\  do { \
        \\    int t = a; \
        \\    a = b; \
        \\    b = t; \
        \\  } while (0)
        \\
    );
}

test "macro body that fits is joined" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#define MAX(a, b) \
        \\  ((a) > (b) ? (a) : (b))
        \\#if defined(A) && \
        \\    defined(B)
        \\int y;
        \\#endif
        \\
    ,
        \\#define MAX(a, b) ((a) > (b) ? (a) : (b))
        \\#if defined(A) && defined(B)
        \\int y;
        \\#endif
        \\
    );
}

test "if 0 regions stay verbatim" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int a;
        \\#if 0
        \\this   is    not C {{
        \\#else
        \\int   b;
        \\#endif
        \\
    ,
        \\int a;
        \\#if 0
        \\this   is    not C {{
        \\#else
        \\int b;
        \\#endif
        \\
    );
}

test "block comment decoration follows the indent" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\        /*
        \\         * one
        \\         * two
        \\         */
        \\        g();
        \\}
        \\
    ,
        \\void f(void) {
        \\  /*
        \\   * one
        \\   * two
        \\   */
        \\  g();
        \\}
        \\
    );
}

test "has_include header names" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#if __has_include(<stdio.h>)
        \\int a;
        \\#endif
        \\
    ,
        \\#if __has_include(<stdio.h>)
        \\int a;
        \\#endif
        \\
    );
}

test "extern C with AfterExternBlock" {
    try expectFormat("{BasedOnStyle: Microsoft}",
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\/* c1 */
        \\#if X
        \\int b;
        \\#endif
        \\/* c3 */
        \\int d;
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
    ,
        \\#ifdef __cplusplus
        \\extern "C"
        \\{
        \\#endif
        \\/* c1 */
        \\#if X
        \\    int b;
        \\#endif
        \\    /* c3 */
        \\    int d;
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
    );
}

test "short function with a wrapped brace" {
    try expectFormat("{BasedOnStyle: LLVM, BreakBeforeBraces: Allman, AllowShortFunctionsOnASingleLine: All}",
        \\int f(void)
        \\{
        \\  return 1;
        \\}
        \\void g(void)
        \\{
        \\}
        \\
    ,
        \\int f(void) { return 1; }
        \\void g(void) {}
        \\
    );
}

test "empty line inside a statement keeps its break" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\  if (a) {
        \\    b();
        \\  }
        \\
        \\  else {
        \\    c();
        \\  }
        \\  g(1,
        \\
        \\    2);
        \\}
        \\
    ,
        \\void f(void) {
        \\  if (a) {
        \\    b();
        \\  }
        \\
        \\  else {
        \\    c();
        \\  }
        \\  g(1,
        \\
        \\    2);
        \\}
        \\
    );
}

test "case blocks and break" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(int x) {
        \\  switch (x) {
        \\  case 1: {
        \\    y();
        \\  } break;
        \\  default:
        \\    break;
        \\  }
        \\}
        \\
    ,
        \\void f(int x) {
        \\  switch (x) {
        \\  case 1: {
        \\    y();
        \\  } break;
        \\  default:
        \\    break;
        \\  }
        \\}
        \\
    );
}

test "case blocks with AfterCaseLabel" {
    try expectFormat("{BasedOnStyle: LLVM, BreakBeforeBraces: Allman, IndentCaseLabels: true}",
        \\void f(int x) {
        \\  switch (x) {
        \\  case 1: {
        \\    y();
        \\  } break;
        \\  }
        \\}
        \\
    ,
        \\void f(int x)
        \\{
        \\  switch (x)
        \\  {
        \\    case 1:
        \\    {
        \\      y();
        \\    }
        \\    break;
        \\  }
        \\}
        \\
    );
}

test "function pointer casts, label addresses, asm operands" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\  ((void (*)(int, void *))rt[n])(ret, x);
        \\  static void *t[] = {&&l1};
        \\  goto *p;
        \\  __asm__ volatile("nop" ::: "memory");
        \\  __asm__ volatile("nop" : : : "memory");
        \\l1:;
        \\}
        \\LUA_API int(lua_close)(lua_State *L);
        \\
    ,
        \\void f(void) {
        \\  ((void (*)(int, void *))rt[n])(ret, x);
        \\  static void *t[] = {&&l1};
        \\  goto *p;
        \\  __asm__ volatile("nop" ::: "memory");
        \\  __asm__ volatile("nop" : : : "memory");
        \\l1:;
        \\}
        \\LUA_API int(lua_close)(lua_State *L);
        \\
    );
}

test "stringizing after a comma" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#define CHECK(S, t) check(S, sizeof(t),#t)
        \\#define PR(fmt, ...) printk(fmt,##__VA_ARGS__)
        \\
    ,
        \\#define CHECK(S, t) check(S, sizeof(t), #t)
        \\#define PR(fmt, ...) printk(fmt, ##__VA_ARGS__)
        \\
    );
}

test "braced list with a trailing comma" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int a[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,};
        \\int b[] = {100, 2, 3, 4,};
        \\struct s t = {1, "abc", 3,};
        \\int c[] = {1, 2, 3};
        \\
    ,
        \\int a[] = {
        \\    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
        \\};
        \\int b[] = {
        \\    100,
        \\    2,
        \\    3,
        \\    4,
        \\};
        \\struct s t = {
        \\    1,
        \\    "abc",
        \\    3,
        \\};
        \\int c[] = {1, 2, 3};
        \\
    );
}

test "comment line levels" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(int x) {
        \\  switch (x) {
        \\  // at the label
        \\  case 1:
        \\      // deeper
        \\  case 2:
        \\    break;
        \\  }
        \\// before a directive
        \\#if X
        \\  g();
        \\#endif
        \\}
        \\
    ,
        \\void f(int x) {
        \\  switch (x) {
        \\  // at the label
        \\  case 1:
        \\    // deeper
        \\  case 2:
        \\    break;
        \\  }
        \\// before a directive
        \\#if X
        \\  g();
        \\#endif
        \\}
        \\
    );
}

test "argument after a broken string literal chain" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\  printf("a %s "
        \\         "b", x, y);
        \\}
        \\
    ,
        \\void f(void) {
        \\  printf("a %s "
        \\         "b",
        \\         x, y);
        \\}
        \\
    );
}

test "align consecutive assignments" {
    try expectFormat("{BasedOnStyle: LLVM, AlignConsecutiveAssignments: Consecutive}",
        \\void f(void) {
        \\  int i = 0;
        \\  double dd = 1.0;
        \\  *p = 2;
        \\  a = b = 3;
        \\  x = 1;
        \\  longer = 2;
        \\
        \\  y = 3;
        \\}
        \\
    ,
        \\void f(void) {
        \\  int i     = 0;
        \\  double dd = 1.0;
        \\  *p        = 2;
        \\  a = b  = 3;
        \\  x      = 1;
        \\  longer = 2;
        \\
        \\  y = 3;
        \\}
        \\
    );
}

test "align consecutive declarations" {
    try expectFormat("{BasedOnStyle: LLVM, AlignConsecutiveDeclarations: Consecutive}",
        \\static int a = 1;
        \\unsigned long bb = 2;
        \\char *ccc = "x";
        \\typedef unsigned int u32;
        \\float **f(int a);
        \\int arr[3];
        \\
    ,
        \\static int           a = 1;
        \\unsigned long        bb = 2;
        \\char                *ccc = "x";
        \\typedef unsigned int u32;
        \\float              **f(int a);
        \\int                  arr[3];
        \\
    );
}

test "align across empty lines and comments" {
    try expectFormat("{BasedOnStyle: LLVM, AlignConsecutiveAssignments: AcrossEmptyLinesAndComments, AlignConsecutiveDeclarations: AcrossEmptyLinesAndComments}",
        \\int a = 1;
        \\
        \\// c
        \\long bbb = 2;
        \\
    ,
        \\int  a   = 1;
        \\
        \\// c
        \\long bbb = 2;
        \\
    );
}

test "pointer alignment left with aligned declarations" {
    try expectFormat("{BasedOnStyle: LLVM, PointerAlignment: Left, AlignConsecutiveDeclarations: Consecutive}",
        \\int *a;
        \\unsigned long **bb;
        \\char c;
        \\
    ,
        \\int*            a;
        \\unsigned long** bb;
        \\char            c;
        \\
    );
}

test "always break before multiline strings" {
    try expectFormat("{BasedOnStyle: Google}",
        \\void f(void) {
        \\  printf("usage: fib n"
        \\         "Compute");
        \\  g(x, "a"
        \\       "b");
        \\  return "a"
        \\         "b";
        \\}
        \\
    ,
        \\void f(void) {
        \\  printf(
        \\      "usage: fib n"
        \\      "Compute");
        \\  g(x,
        \\    "a"
        \\    "b");
        \\  return "a"
        \\         "b";
        \\}
        \\
    );
}

test "pragma arguments are spaced like code" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#pragma pack(push,1)
        \\#pragma warning(disable:4996)
        \\#pragma comment(lib,"ws2_32.lib")
        \\#pragma once
        \\
    ,
        \\#pragma pack(push, 1)
        \\#pragma warning(disable : 4996)
        \\#pragma comment(lib, "ws2_32.lib")
        \\#pragma once
        \\
    );
}

test "trailing comment width ignores trailing spaces" {
    try expectFormat("{BasedOnStyle: Google}", "int consoleplayer;          // player taking events and displaying \n" ++
        "int totalkills, totalitems, totalsecret;    // for intermission \n",
        \\int consoleplayer;                        // player taking events and displaying
        \\int totalkills, totalitems, totalsecret;  // for intermission
        \\
    );
}

test "adjacent string literals always break" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\const char *u = "abc" "def";
        \\void f(void) { g("a" "b", x); }
        \\
    ,
        \\const char *u = "abc"
        \\                "def";
        \\void f(void) {
        \\  g("a"
        \\    "b",
        \\    x);
        \\}
        \\
    );
}

test "identifiers next to strings and empty macro arguments" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\__asm__(_"callx4: call "_"x4; ret;");
        \\int j[] = {t(1, 2, 3), t(6,, 7), t(10,, ), t(,, 12)};
        \\
    ,
        \\__asm__(_ "callx4: call " _ "x4; ret;");
        \\int j[] = {t(1, 2, 3), t(6, , 7), t(10, , ), t(, , 12)};
        \\
    );
}

// Line breaking (phase 3): expected outputs are clang-format 22.1.8's.

test "break call arguments" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\  result = some_function_name(first_argument_value, second_argument_value, third_argument_value);
        \\}
        \\
    ,
        \\void f(void) {
        \\  result = some_function_name(first_argument_value, second_argument_value,
        \\                              third_argument_value);
        \\}
        \\
    );
}

test "align after open bracket off" {
    try expectFormat("{BasedOnStyle: LLVM, AlignAfterOpenBracket: DontAlign}",
        \\void f(void) {
        \\  result = some_function_name(first_argument_value, second_argument_value, third_argument_value);
        \\}
        \\
    ,
        \\void f(void) {
        \\  result = some_function_name(
        \\      first_argument_value, second_argument_value, third_argument_value);
        \\}
        \\
    );
}

test "bin pack arguments off" {
    try expectFormat("{BasedOnStyle: LLVM, BinPackArguments: false}",
        \\void f(void) {
        \\  call(first_argument_value, second_argument_value, third_argument_value, fourth_argument);
        \\}
        \\
    ,
        \\void f(void) {
        \\  call(first_argument_value,
        \\       second_argument_value,
        \\       third_argument_value,
        \\       fourth_argument);
        \\}
        \\
    );
}

test "bin pack parameters off" {
    try expectFormat("{BasedOnStyle: LLVM, BinPackParameters: OnePerLine}",
        \\int function_with_many_parameters(int first_parameter, int second_parameter, int third);
        \\
    ,
        \\int function_with_many_parameters(int first_parameter,
        \\                                  int second_parameter,
        \\                                  int third);
        \\
    );
}

test "break before binary operators" {
    try expectFormat("{BasedOnStyle: LLVM, BreakBeforeBinaryOperators: All}",
        \\int f(void) {
        \\  return first_operand_value + second_operand_value * third_operand_value - fourth_operand_value;
        \\}
        \\
    ,
        \\int f(void) {
        \\  return first_operand_value + second_operand_value * third_operand_value
        \\         - fourth_operand_value;
        \\}
        \\
    );
}

test "binary operators break after" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(void) {
        \\  if (first_condition_value && second_condition_value || third_condition_value && fourth_value)
        \\    return 1;
        \\  return 0;
        \\}
        \\
    ,
        \\int f(void) {
        \\  if (first_condition_value && second_condition_value ||
        \\      third_condition_value && fourth_value)
        \\    return 1;
        \\  return 0;
        \\}
        \\
    );
}

test "ternary operators" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(void) {
        \\  value = some_long_condition_expression ? first_alternative_value : second_alternative_value;
        \\}
        \\
    ,
        \\int f(void) {
        \\  value = some_long_condition_expression ? first_alternative_value
        \\                                         : second_alternative_value;
        \\}
        \\
    );
}

test "ternary operators break after" {
    try expectFormat("{BasedOnStyle: LLVM, BreakBeforeTernaryOperators: false}",
        \\int f(void) {
        \\  value = some_long_condition_expression ? first_alternative_value : second_alternative_value;
        \\}
        \\
    ,
        \\int f(void) {
        \\  value = some_long_condition_expression ? first_alternative_value :
        \\                                           second_alternative_value;
        \\}
        \\
    );
}

test "continuation indent width" {
    try expectFormat("{BasedOnStyle: LLVM, ContinuationIndentWidth: 8}",
        \\void f(void) {
        \\  some_variable_name = first_operand_value + second_operand_value + third_operand_value;
        \\}
        \\
    ,
        \\void f(void) {
        \\  some_variable_name =
        \\          first_operand_value + second_operand_value + third_operand_value;
        \\}
        \\
    );
}

test "break after return type" {
    try expectFormat("{BasedOnStyle: LLVM, BreakAfterReturnType: All}",
        \\static int f(int a) { return a; }
        \\int g(int b);
        \\
    ,
        \\static int
        \\f(int a) {
        \\  return a;
        \\}
        \\int
        \\g(int b);
        \\
    );
}

test "break after return type top level definitions" {
    try expectFormat("{BasedOnStyle: LLVM, BreakAfterReturnType: TopLevelDefinitions}",
        \\static int f(int a) { return a; }
        \\int g(int b);
        \\
    ,
        \\static int
        \\f(int a) {
        \\  return a;
        \\}
        \\int g(int b);
        \\
    );
}

test "long declaration breaks before function name" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\static struct very_long_structure_type_name *lookup_the_structure(const char *name, int flags);
        \\
    ,
        \\static struct very_long_structure_type_name *
        \\lookup_the_structure(const char *name, int flags);
        \\
    );
}

test "string literals are broken" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\  printf("  -b           compile with built-in memory and bounds checker (implies -g)\n", x);
        \\}
        \\
    ,
        \\void f(void) {
        \\  printf("  -b           compile with built-in memory and bounds checker "
        \\         "(implies -g)\n",
        \\         x);
        \\}
        \\
    );
}

test "string literals kept with BreakStringLiterals off" {
    try expectFormat("{BasedOnStyle: LLVM, BreakStringLiterals: false}",
        \\void f(void) {
        \\  printf("  -b           compile with built-in memory and bounds checker (implies -g)\n", x);
        \\}
        \\
    ,
        \\void f(void) {
        \\  printf(
        \\      "  -b           compile with built-in memory and bounds checker (implies -g)\n",
        \\      x);
        \\}
        \\
    );
}

test "line comments are broken" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\// boolean is cast to int* in doom. so to keep size the same, make boolean an int.
        \\int x;
        \\
    ,
        \\// boolean is cast to int* in doom. so to keep size the same, make boolean an
        \\// int.
        \\int x;
        \\
    );
}

test "trailing comment breaks instead of code" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(void) {
        \\  i_obj = i_obj ? i_obj : argc; // An empty archive will be generated if no input file is given
        \\}
        \\
    ,
        \\int f(void) {
        \\  i_obj = i_obj ? i_obj : argc; // An empty archive will be generated if no
        \\                                // input file is given
        \\}
        \\
    );
}

test "comments kept with ReflowComments off" {
    try expectFormat("{BasedOnStyle: LLVM, ReflowComments: Never}",
        \\// boolean is cast to int* in doom. so to keep size the same, make boolean an int.
        \\int x;
        \\
    ,
        \\// boolean is cast to int* in doom. so to keep size the same, make boolean an int.
        \\int x;
        \\
    );
}

test "long if condition in a directive" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#if defined(HAVE_IMMINTRIN_H) && !defined(SDL_DISABLE_IMMINTRIN_H) && (defined(__x86_64__) || defined(_M_X64))
        \\#include <immintrin.h>
        \\#endif
        \\
    ,
        \\#if defined(HAVE_IMMINTRIN_H) && !defined(SDL_DISABLE_IMMINTRIN_H) &&          \
        \\    (defined(__x86_64__) || defined(_M_X64))
        \\#include <immintrin.h>
        \\#endif
        \\
    );
}

test "braced initializer breaks" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\static const struct entry table_entry = {first_member_value, second_member_value, third_value};
        \\
    ,
        \\static const struct entry table_entry = {first_member_value,
        \\                                         second_member_value, third_value};
        \\
    );
}

test "short lines are joined" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(int a,
        \\      int b) {
        \\  return a +
        \\         b;
        \\}
        \\
    ,
        \\int f(int a, int b) { return a + b; }
        \\
    );
}

test "google penalties" {
    try expectFormat("{BasedOnStyle: Google}",
        \\void f(void) {
        \\  result = some_function_name(first_argument_value, second_argument_value, third_argument_value);
        \\}
        \\
    ,
        \\void f(void) {
        \\  result = some_function_name(first_argument_value, second_argument_value,
        \\                              third_argument_value);
        \\}
        \\
    );
}

test "column limit zero keeps breaks" {
    try expectFormat("{BasedOnStyle: LLVM, ColumnLimit: 0}",
        \\int f(void) {
        \\  return first_operand_value +
        \\      second_operand_value + third_operand_value;
        \\}
        \\
    ,
        \\int f(void) {
        \\  return first_operand_value +
        \\         second_operand_value + third_operand_value;
        \\}
        \\
    );
}

test "function returning a struct" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\struct big_struct tst_big(struct big_struct tst)
        \\{
        \\   return tst;
        \\}
        \\
    ,
        \\struct big_struct tst_big(struct big_struct tst) { return tst; }
        \\
    );
}

test "comment before an unbraced body" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(int idx) {
        \\  if (idx == 0)
        \\    /* idx=0: r10 */
        \\    return idx + 10;
        \\  else
        \\    return 0;
        \\}
        \\
    ,
        \\int f(int idx) {
        \\  if (idx == 0)
        \\    /* idx=0: r10 */
        \\    return idx + 10;
        \\  else
        \\    return 0;
        \\}
        \\
    );
}

test "line comment section moves with its trailing comment" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f(void) {
        \\  if (opcode_nos == 0xa || opcode_nos == 0xb || opcode_nos == 0x8 || opcode_nos == 0x9) // cmp
        \\    operands |= ENCODE_SET_CONDITION_CODES; // force S set, otherwise it's a
        \\                                            // completely different instruction.
        \\}
        \\
    ,
        \\void f(void) {
        \\  if (opcode_nos == 0xa || opcode_nos == 0xb || opcode_nos == 0x8 ||
        \\      opcode_nos == 0x9)                    // cmp
        \\    operands |= ENCODE_SET_CONDITION_CODES; // force S set, otherwise it's a
        \\                                            // completely different instruction.
        \\}
        \\
    );
}

test "leading macro before a function name" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\SHSTDAPI_(HINSTANCE) ShellExecuteA(HWND hwnd,LPCSTR lpOperation,LPCSTR lpFile,LPCSTR lpParameters,LPCSTR lpDirectory,INT nShowCmd);
        \\_CRTIMP _purecall_handler __cdecl _set_purecall_handler(_purecall_handler _Handler);
        \\
    ,
        \\SHSTDAPI_(HINSTANCE)
        \\ShellExecuteA(HWND hwnd, LPCSTR lpOperation, LPCSTR lpFile, LPCSTR lpParameters,
        \\              LPCSTR lpDirectory, INT nShowCmd);
        \\_CRTIMP _purecall_handler __cdecl
        \\_set_purecall_handler(_purecall_handler _Handler);
        \\
    );
}

test "pointer parameters after macro types" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\HPEN CreatePenIndirect(CONST LOGPEN *plpen);
        \\extern int __cdecl fegetenv(fenv_t *envp);
        \\
    ,
        \\HPEN CreatePenIndirect(CONST LOGPEN *plpen);
        \\extern int __cdecl fegetenv(fenv_t *envp);
        \\
    );
}

test "K&R parameter declarations end the line" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\int f(a, b)
        \\int a;
        \\char *b;
        \\{
        \\return a;
        \\}
        \\X2 chain4(two,o,p,q)
        \\X3 chain4(o,two,p,q)
        \\
    ,
        \\int f(a, b)
        \\int a;
        \\char *b;
        \\{
        \\  return a;
        \\}
        \\X2 chain4(two, o, p, q)
        \\X3 chain4(o, two, p, q)
        \\
    );
}

test "block comments are re-indented, broken and reflowed" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\/* Only enable HIDAPI support if you want to support Steam Controllers on iOS and tvOS */
        \\int x; /* a trailing comment that is much too long to fit within the column limit */
        \\void f() {
        \\    /* decorated
        \\       * badly
        \\     */
        \\  /*
        \\   * Using the SDL_HINT_GAMECONTROLLERCONFIG hint or the SDL_GameControllerAddMapping() you
        \\   * can add support.
        \\   */
        \\}
        \\
    ,
        \\/* Only enable HIDAPI support if you want to support Steam Controllers on iOS
        \\ * and tvOS */
        \\int x; /* a trailing comment that is much too long to fit within the column
        \\          limit */
        \\void f() {
        \\  /* decorated
        \\   * badly
        \\   */
        \\  /*
        \\   * Using the SDL_HINT_GAMECONTROLLERCONFIG hint or the
        \\   * SDL_GameControllerAddMapping() you can add support.
        \\   */
        \\}
        \\
    );
}

test "comments after a scope end are not aligned" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f() {
        \\  if (x) {
        \\    y = 1;
        \\  } /* end if */
        \\  z = 2; /* set */
        \\  do {
        \\    w = 3;
        \\  } while (w); /* loop */
        \\}
        \\
    ,
        \\void f() {
        \\  if (x) {
        \\    y = 1;
        \\  } /* end if */
        \\  z = 2; /* set */
        \\  do {
        \\    w = 3;
        \\  } while (w); /* loop */
        \\}
        \\
    );
}

test "casts and calling convention function pointers" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\typedef void(SDLCALL *Callback)(void *userdata, Uint8 *stream, int len);
        \\struct S {
        \\  int(SDLCALL *close)(struct RW *context);
        \\};
        \\void f() {
        \\  ElfW(Sym) *sym = &((ElfW(Sym) *)symtab->data)[i];
        \\  if (t != (time_t)(l_timet)t || t == (time_t)(-1)) return;
        \\  lua_CFunction f = (lua_CFunction)(voidf)GetProcAddress((HMODULE)lib, sym);
        \\  right = ((sep)*vol) / 127;
        \\  y = (DWORD)-4;
        \\}
        \\#define A ((wchar_t)-1)
        \\
    ,
        \\typedef void(SDLCALL *Callback)(void *userdata, Uint8 *stream, int len);
        \\struct S {
        \\  int(SDLCALL *close)(struct RW *context);
        \\};
        \\void f() {
        \\  ElfW(Sym) *sym = &((ElfW(Sym) *)symtab->data)[i];
        \\  if (t != (time_t)(l_timet)t || t == (time_t)(-1))
        \\    return;
        \\  lua_CFunction f = (lua_CFunction)(voidf)GetProcAddress((HMODULE)lib, sym);
        \\  right = ((sep)*vol) / 127;
        \\  y = (DWORD)-4;
        \\}
        \\#define A ((wchar_t) - 1)
        \\
    );
}

test "inline asm operand lists break before every colon" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f() {
        \\  __asm__("x" : "=r" (a) : "0" (b), "r"(c));
        \\  asm volatile("bswapl %0 ; bswapl %1 ; xchgl %0,%1 more more" : "=r"(v.s.a), "=r"(v.s.b) : "0"(v.s.a), "1"(v.s.b));
        \\  __asm__ __volatile__("mov %0, %1" : [out] "=r"(x) : [in] "r"(y) : "memory", "cc", "more", "clobbers");
        \\}
        \\
    ,
        \\void f() {
        \\  __asm__("x" : "=r"(a) : "0"(b), "r"(c));
        \\  asm volatile("bswapl %0 ; bswapl %1 ; xchgl %0,%1 more more"
        \\               : "=r"(v.s.a), "=r"(v.s.b)
        \\               : "0"(v.s.a), "1"(v.s.b));
        \\  __asm__ __volatile__("mov %0, %1"
        \\                       : [out] "=r"(x)
        \\                       : [in] "r"(y)
        \\                       : "memory", "cc", "more", "clobbers");
        \\}
        \\
    );
}

test "chained conditionals line up their question marks" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\void f() {
        \\  x = a ? 1 : 2;
        \\  yyyy = bbbb ? 3 : 4;
        \\  if (a ? b : c) g();
        \\  int is_null = mc_test__is_addr(v.kind) ? v.p == 0 : mc_test__is_integral(v.kind) ? mc_test__as_addr(v) == 0 : 0;
        \\  r = (cond_a ? first_value_long_name : cond_b ? second_value_long : third_value_name_x) + 1;
        \\  g(aaaaaaaaaaaaaaaaaaaa ? bbbbbbbbbbbbbbbbbbbbbbbb : cccccccccccccccc, xxxxxxxxxxxxxxxxxxxxx ? y : z);
        \\  return bt == VT_BYTE || bt == VT_BOOL ? 1 : bt == VT_SHORT ? 2 : bt == VT_INT ? 4 : bt == VT_LLONG ? 8 : 0;
        \\}
        \\
    ,
        \\void f() {
        \\  x = a ? 1 : 2;
        \\  yyyy = bbbb ? 3 : 4;
        \\  if (a ? b : c)
        \\    g();
        \\  int is_null = mc_test__is_addr(v.kind)       ? v.p == 0
        \\                : mc_test__is_integral(v.kind) ? mc_test__as_addr(v) == 0
        \\                                               : 0;
        \\  r = (cond_a   ? first_value_long_name
        \\       : cond_b ? second_value_long
        \\                : third_value_name_x) +
        \\      1;
        \\  g(aaaaaaaaaaaaaaaaaaaa ? bbbbbbbbbbbbbbbbbbbbbbbb : cccccccccccccccc,
        \\    xxxxxxxxxxxxxxxxxxxxx ? y : z);
        \\  return bt == VT_BYTE || bt == VT_BOOL ? 1
        \\         : bt == VT_SHORT               ? 2
        \\         : bt == VT_INT                 ? 4
        \\         : bt == VT_LLONG               ? 8
        \\                                        : 0;
        \\}
        \\
    );
}

test "function pointer typedefs with a pointer macro" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\typedef void (APIENTRYP PFNA)(GLenum mode);
        \\typedef GLuint (APIENTRYP PFNB)(GLenum mode);
        \\typedef const GLubyte *(APIENTRYP PFNC)(GLenum name);
        \\struct S { void (APIENTRYP f)(int); };
        \\
    ,
        \\typedef void(APIENTRYP PFNA)(GLenum mode);
        \\typedef GLuint(APIENTRYP PFNB)(GLenum mode);
        \\typedef const GLubyte *(APIENTRYP PFNC)(GLenum name);
        \\struct S {
        \\  void(APIENTRYP f)(int);
        \\};
        \\
    );
}

test "generic selections and empty lines in macro bodies" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#define V(x) _Generic((x), _Bool: vb, unsigned long long: vu, default: vd)
        \\int g = _Generic(x, char: 1, default: 2);
        \\#define R \
        \\  REDIR(a) \
        \\  \
        \\  REDIR(b)
        \\#define A(expr) extern void t(int[(expr) ? 1 : -1])
        \\
    ,
        \\#define V(x) _Generic((x), _Bool: vb, unsigned long long: vu, default: vd)
        \\int g = _Generic(x, char: 1, default: 2);
        \\#define R                                                                      \
        \\  REDIR(a)                                                                     \
        \\                                                                               \
        \\  REDIR(b)
        \\#define A(expr) extern void t(int[(expr) ? 1 : -1])
        \\
    );
}

test "block comments in directives break with escaped newlines" {
    try expectFormat("{BasedOnStyle: LLVM}",
        \\#define ARM64_MUL_REG 0x1B000000U /* Base opcode, Rm/Rn/Rd must be filled in */
        \\#if defined(SDL_VIDEO_DRIVER_MIR) /* no longer available, left for API/ABI compatibility. Remove in 2.1! */
        \\#endif
        \\#if defined(__MINGW32__) && defined(GL_NO_STDCALL) || defined(UNDER_CE) /* The generated DLLs by MingW with STDCALL are not compatible with the ones done by Microsoft compilers */
        \\#endif
        \\
    ,
        \\#define ARM64_MUL_REG 0x1B000000U /* Base opcode, Rm/Rn/Rd must be filled in   \
        \\                                   */
        \\#if defined(SDL_VIDEO_DRIVER_MIR) /* no longer available, left for API/ABI     \
        \\                                     compatibility. Remove in 2.1! */
        \\#endif
        \\#if defined(__MINGW32__) && defined(GL_NO_STDCALL) ||                          \
        \\    defined(                                                                   \
        \\        UNDER_CE) /* The generated DLLs by MingW with STDCALL are not          \
        \\                     compatible with the ones done by Microsoft compilers */
        \\#endif
        \\
    );
}

test "block comments in directives with AlignEscapedNewlines Left" {
    try expectFormat("{BasedOnStyle: LLVM, AlignEscapedNewlines: Left}",
        \\#define ARM64_MUL_REG 0x1B000000U /* Base opcode, Rm/Rn/Rd must be filled in */
        \\#if defined(SDL_VIDEO_DRIVER_MIR) /* no longer available, left for API/ABI compatibility. Remove in 2.1! */
        \\#endif
        \\#if defined(__MINGW32__) && defined(GL_NO_STDCALL) || defined(UNDER_CE) /* The generated DLLs by MingW with STDCALL are not compatible with the ones done by Microsoft compilers */
        \\#endif
        \\
    ,
        \\#define ARM64_MUL_REG 0x1B000000U /* Base opcode, Rm/Rn/Rd must be filled in \
        \\                                   */
        \\#if defined(SDL_VIDEO_DRIVER_MIR) /* no longer available, left for API/ABI \
        \\                                     compatibility. Remove in 2.1! */
        \\#endif
        \\#if defined(__MINGW32__) && defined(GL_NO_STDCALL) ||                 \
        \\    defined(                                                          \
        \\        UNDER_CE) /* The generated DLLs by MingW with STDCALL are not \
        \\                     compatible with the ones done by Microsoft compilers */
        \\#endif
        \\
    );
}

test "block comments broken in macro definitions" {
    try expectFormat("{BasedOnStyle: Google}",
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO12 529 /* DTP-rel. ADD imm. from 11:0. */
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO12 529 /* DTP-rel. ADD imm. from 11:0.  */
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO1 529 /* DTP-rel. ADD imm. from 11:0. more */
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO1 529 /* DTP-rel. ADD imm. from 11:0. more words here and more words still and more */
        \\
    ,
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO12 529 /* DTP-rel. ADD imm. from 11:0. */
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO12 529 /* DTP-rel. ADD imm. from 11:0. */
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO1 \
        \\  529 /* DTP-rel. ADD imm. from 11:0. more */
        \\#define R_AARCH64_TLSLD_ADD_DTPREL_LO1                                         \
        \\  529 /* DTP-rel. ADD imm. from 11:0. more words here and more words still and \
        \\         more */
        \\
    );
}
