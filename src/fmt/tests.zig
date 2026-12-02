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
