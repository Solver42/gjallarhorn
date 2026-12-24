package gjallarhorn

import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/slashpath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

g_indent_spaces           : string
g_socket_path_c           : cstring
g_project_root_markers    : []string
g_project_root_prefix     : string
g_odin_root               : string
g_odin_root_lookup_failed : bool
g_persistent_allocator    : mem.Allocator
g_project_symbol_index    : Symbol_Index
g_indexed_files           : map[string]^Indexed_File
g_package_by_directory    : map[string]^Imported_Package
g_import_index_arena      : virtual.Arena
g_request_file            : ^Indexed_File

DEV :: #config(DEV, false)

IDLE_SHUTDOWN_MILLISECONDS  :: #config(IDLE_SHUTDOWN_MILLISECONDS, 120_000)
CLIENT_READ_TIMEOUT_SECONDS :: 2

Struct_Field :: struct {
    name        : string,
    type        : string,
    is_embedded : bool,
    location    : Symbol_Reference,
}

Type_Definition :: union { Struct_Definition, Enum_Definition }

Struct_Definition :: struct {
    fields   : [dynamic]Struct_Field,
    location : Symbol_Reference,
}

Enum_Definition :: struct {
    values   : [dynamic]string,
    location : Symbol_Reference,
}

Union_Definition :: struct {
    variants : [dynamic]string,
    location : Symbol_Reference,
}

Proc_Definition :: struct {
    parameters   : [dynamic]string,
    returns  : [dynamic]string,
    location : Symbol_Reference,
}

Symbol_Reference :: struct {
    file   : string,
    line   : int,
    column : int,
}

Imported_Package :: struct {
    arena              : virtual.Arena,
    structs            : map[string]Struct_Definition,
    enums              : map[string]Enum_Definition,
    unions             : map[string]Union_Definition,
    procs              : map[string]Proc_Definition,
    variables          : map[string]string,
    variable_locations : map[string]Symbol_Reference,
}

Symbol_Index :: struct {
	project_structs              : map[string]Struct_Definition,
	project_enums                : map[string]Enum_Definition,
	project_unions               : map[string]Union_Definition,
	project_procs                : map[string]Proc_Definition,
	project_variables            : map[string]string,
	project_variable_locations   : map[string]Symbol_Reference,
	project_constants            : map[string]string,
	import_aliases               : map[string]string,
	imported_package_directories : map[string]string,
	all_imported_structs         : map[string]Struct_Definition,
	all_imported_enums           : map[string]Enum_Definition,
	imported_struct_origin_alias : map[string]string,
	imported_enum_origin_alias   : map[string]string,
	imported_struct_conflicts    : map[string][dynamic]string,
	imported_enum_conflicts      : map[string][dynamic]string,
}

Indexed_File :: struct {
	arena                      : virtual.Arena,
	path                       : string,
	directory                  : string,
	source                     : string,
	content_hash               : u64,
	is_project_file            : bool,
	declarations               : Parsed_File_Declarations,
	import_package_directories : map[string]string,
}

Token_Kind :: enum { EOF, Identifier, String_Literal, Double_Colon, Open_Brace, Close_Brace, Comma, Colon, Hash, Other }

Token :: struct {
	kind   : Token_Kind,
	text   : string,
	line   : int,
	column : int,
}

Lexer :: struct {
    source              : string,
    pos                 : int,
    line                : int,
    column              : int,
    block_comment_depth : int,
    has_buffered_token  : bool,
    buffered_token      : Token,
}

lexer_from_source :: proc(source: string) -> Lexer { return {source = source, line = 1, column = 1} }

is_identifier_start_byte :: proc(byte_value: u8) -> bool {
    return byte_value == '_' || (byte_value >= 'a' && byte_value <= 'z') || (byte_value >= 'A' && byte_value <= 'Z') || byte_value >= 0x80
}

is_identifier_byte :: proc(byte_value: u8) -> bool {
    return is_identifier_start_byte(byte_value) || (byte_value >= '0' && byte_value <= '9')
}

lexer_advance_one_byte :: proc(lexer: ^Lexer) {
    if lexer.pos >= len(lexer.source) { return }
    current_byte := lexer.source[lexer.pos]
    lexer.pos += 1
    if current_byte == '\n' { lexer.line += 1; lexer.column = 1 } else { lexer.column += 1 }
}

lexer_skip_whitespace_and_comments :: proc(lexer: ^Lexer) {
    for lexer.pos < len(lexer.source) {
        current_byte := lexer.source[lexer.pos]
        next_byte    := lexer.source[lexer.pos+1] if lexer.pos+1 < len(lexer.source) else 0

        if lexer.block_comment_depth > 0 {
            if current_byte == '*' && next_byte == '/' { lexer.pos += 2; lexer.column += 2; lexer.block_comment_depth -= 1; continue }
            if current_byte == '/' && next_byte == '*' { lexer.pos += 2; lexer.column += 2; lexer.block_comment_depth += 1; continue }
            lexer_advance_one_byte(lexer)
            continue
        }

        if current_byte == ' ' || current_byte == '\t' || current_byte == '\r' || current_byte == '\n' { lexer_advance_one_byte(lexer); continue }
        if current_byte == '/' && next_byte == '/' { for lexer.pos < len(lexer.source) && lexer.source[lexer.pos] != '\n' { lexer.pos += 1 }; continue }
        if current_byte == '/' && next_byte == '*' { lexer.pos += 2; lexer.column += 2; lexer.block_comment_depth = 1; continue }
        break
    }
}

lexer_scan_quoted_literal :: proc(lexer: ^Lexer, quote_byte: u8) -> (content_end: int) {
    for lexer.pos < len(lexer.source) {
        literal_byte := lexer.source[lexer.pos]
        if literal_byte == quote_byte || literal_byte == '\n' { break }
        lexer_advance_one_byte(lexer)
        if literal_byte == '\\' && lexer.pos < len(lexer.source) && lexer.source[lexer.pos] != '\n' { lexer_advance_one_byte(lexer) }
    }
    content_end = lexer.pos
    if lexer.pos < len(lexer.source) && lexer.source[lexer.pos] == quote_byte { lexer_advance_one_byte(lexer) }
    return
}

@(rodata)
g_skimmer_special_bytes := [256]bool{'{' = true, '}' = true, '\n' = true, '"' = true, '\'' = true, '`' = true, '/' = true}

lexer_skip_literal_or_comment :: proc(lexer: ^Lexer) {
    current_byte := lexer.source[lexer.pos]
    switch current_byte {
    case '"', '\'':
        lexer_advance_one_byte(lexer)
        lexer_scan_quoted_literal(lexer, current_byte)
    case '`':
        lexer_advance_one_byte(lexer)
        for lexer.pos < len(lexer.source) && lexer.source[lexer.pos] != '`' { lexer_advance_one_byte(lexer) }
        lexer_advance_one_byte(lexer)
    case '/':
        next_byte := lexer.source[lexer.pos+1] if lexer.pos+1 < len(lexer.source) else 0
        if next_byte == '/' {
            for lexer.pos < len(lexer.source) && lexer.source[lexer.pos] != '\n' { lexer.pos += 1 }
        } else if next_byte == '*' {
            lexer.pos += 2; lexer.column += 2
            lexer.block_comment_depth = 1
            lexer_skip_whitespace_and_comments(lexer)
        } else {
            lexer.pos += 1; lexer.column += 1
        }
    }
}

lexer_skip_balanced_block :: proc(lexer: ^Lexer) -> (close_line: int, terminated: bool) {
    source      := lexer.source
    position    := lexer.pos
    line        := lexer.line
    line_start  := position - (lexer.column - 1)
    depth       := 1
    for {
        for position < len(source) && !g_skimmer_special_bytes[source[position]] { position += 1 }
        if position >= len(source) { break }
        switch source[position] {
        case '{':
            depth += 1
            position += 1
        case '}':
            depth -= 1
            close_line = line
            position += 1
            if depth == 0 {
                lexer.pos = position; lexer.line = line; lexer.column = position - line_start + 1
                return close_line, true
            }
        case '\n':
            position += 1; line += 1; line_start = position
        case:
            lexer.pos = position; lexer.line = line; lexer.column = position - line_start + 1
            lexer_skip_literal_or_comment(lexer)
            position = lexer.pos; line = lexer.line; line_start = position - (lexer.column - 1)
        }
    }
    lexer.pos = position; lexer.line = line; lexer.column = position - line_start + 1
    return line, false
}

lexer_read_token :: proc(lexer: ^Lexer) -> Token {
    lexer_skip_whitespace_and_comments(lexer)
    if lexer.pos >= len(lexer.source) { return {kind = .EOF} }

    start_line   := lexer.line
    start_column := lexer.column
    start        := lexer.pos
    current_byte := lexer.source[lexer.pos]

    if is_identifier_start_byte(current_byte) {
        for lexer.pos < len(lexer.source) && is_identifier_byte(lexer.source[lexer.pos]) { lexer.pos += 1; lexer.column += 1 }
        return {kind = .Identifier, text = lexer.source[start:lexer.pos], line = start_line, column = start_column}
    }

    if current_byte >= '0' && current_byte <= '9' {
        has_base_prefix := current_byte == '0' && lexer.pos+1 < len(lexer.source) && strings.index_byte("bodxzh", lexer.source[lexer.pos+1]) != -1
        for lexer.pos < len(lexer.source) {
            number_byte      := lexer.source[lexer.pos]
            is_fraction_dot  := number_byte == '.' && lexer.pos+1 < len(lexer.source) && lexer.source[lexer.pos+1] >= '0' && lexer.source[lexer.pos+1] <= '9'
            is_exponent_sign := (number_byte == '+' || number_byte == '-') && !has_base_prefix && (lexer.source[lexer.pos-1] == 'e' || lexer.source[lexer.pos-1] == 'E')
            if !is_identifier_byte(number_byte) && !is_fraction_dot && !is_exponent_sign { break }
            lexer.pos += 1; lexer.column += 1
        }
        return {kind = .Other, text = lexer.source[start:lexer.pos], line = start_line, column = start_column}
    }

    if current_byte == '"' {
        lexer_advance_one_byte(lexer)
        content_start := lexer.pos
        content_end   := lexer_scan_quoted_literal(lexer, '"')
        return {kind = .String_Literal, text = lexer.source[content_start:content_end], line = start_line, column = start_column}
    }

    if current_byte == '`' {
        lexer_advance_one_byte(lexer)
        content_start := lexer.pos
        for lexer.pos < len(lexer.source) && lexer.source[lexer.pos] != '`' { lexer_advance_one_byte(lexer) }
        content_end := lexer.pos
        lexer_advance_one_byte(lexer)
        return {kind = .String_Literal, text = lexer.source[content_start:content_end], line = start_line, column = start_column}
    }

    lexer_advance_one_byte(lexer)
    kind := Token_Kind.Other
    switch current_byte {
    case '\'': lexer_scan_quoted_literal(lexer, '\'')
    case '{':  kind = .Open_Brace
    case '}':  kind = .Close_Brace
    case ',':  kind = .Comma
    case '#':  kind = .Hash
    case ':':
        kind = .Colon
        if lexer.pos < len(lexer.source) && lexer.source[lexer.pos] == ':' { lexer_advance_one_byte(lexer); kind = .Double_Colon }
    }
    return {kind = kind, text = lexer.source[start:lexer.pos], line = start_line, column = start_column}
}

lexer_consume_token :: proc(lexer: ^Lexer) -> Token {
    if lexer.has_buffered_token { lexer.has_buffered_token = false; return lexer.buffered_token }
    return lexer_read_token(lexer)
}

lexer_peek_token :: proc(lexer: ^Lexer) -> Token {
    if !lexer.has_buffered_token { lexer.buffered_token = lexer_read_token(lexer); lexer.has_buffered_token = true }
    return lexer.buffered_token
}

directory_contains_root_marker :: proc(directory: string) -> bool {
    for marker in g_project_root_markers {
        path := strings.concatenate({directory, "/", marker}, context.temp_allocator)
        if _, stat_error := os.stat(path, context.temp_allocator); stat_error == nil { return true }
    }
    return false
}

find_project_root :: proc(start_directory: string, allocator := context.allocator) -> string {
    current_directory := start_directory
    for {
        if directory_contains_root_marker(current_directory) { return strings.clone(current_directory, allocator) }
        slash := strings.last_index_byte(current_directory, '/')
        if slash <= 0 { break }
        current_directory = current_directory[:slash]
    }
    return strings.clone(start_directory, allocator)
}

import_alias_from_path :: proc(path: string) -> string {
    last := -1
    for index := 0; index < len(path); index += 1 {
        if path[index] == ':' || path[index] == '/' { last = index }
    }
    if last == -1 { return path }
    return path[last+1:]
}

is_keyword :: proc(word: string) -> bool {
    switch word {
    case "package",
         "if", "else", "when", "for", "switch", "case", "do", "fallthrough",
         "return", "defer", "break", "continue", "where",
         "in", "not_in", "using",
         "distinct", "bit_set", "map", "dynamic",
         "cast", "auto_cast", "transmute",
         "context", "or_else", "or_return":
        return true
    }
    return false
}

lexer_skip_rest_of_line :: proc(lexer: ^Lexer) {
    start_line := lexer.line
    for {
        peeked := lexer_peek_token(lexer)
        if peeked.kind == .EOF || peeked.kind == .Open_Brace || peeked.line > start_line { return }
        lexer_consume_token(lexer)
    }
}

lexer_skip_right_hand_side_until_comma_or_line :: proc(lexer: ^Lexer, stop_line: int, stop_at_body_brace := false) {
    parenthesis_depth := 0
    brace_depth := 0
    for {
        peeked := lexer_peek_token(lexer)
        if peeked.kind == .EOF || peeked.line > stop_line { return }
        if peeked.kind == .Open_Brace && stop_at_body_brace && parenthesis_depth == 0 && brace_depth == 0 { return }
        if peeked.kind == .Open_Brace                                     { brace_depth += 1 }
        if peeked.kind == .Close_Brace && brace_depth > 0                 { brace_depth -= 1 }
        if peeked.kind == .Other && peeked.text == "("                    { parenthesis_depth += 1 }
        if peeked.kind == .Other && peeked.text == ")" && parenthesis_depth > 0 { parenthesis_depth -= 1 }
        if peeked.kind == .Comma && parenthesis_depth == 0 && brace_depth == 0  { return }
        lexer_consume_token(lexer)
    }
}

lexer_read_type_expression :: proc(lexer: ^Lexer, stop_check: proc(Token_Kind, string) -> bool, max_line := max(int)) -> string {
    builder             := strings.builder_make(context.allocator)
    previous_was_dot    := false
    previous_token_text := ""
    nesting_depth       := 0
    for {
        peeked := lexer_peek_token(lexer)
        if peeked.kind == .EOF || peeked.line > max_line { break }
        calling_convention := peeked.kind == .String_Literal && previous_token_text == "proc"
        if nesting_depth == 0 && !calling_convention && stop_check(peeked.kind, peeked.text) { break }
        if peeked.kind == .Identifier && !previous_was_dot {
            saved := lexer^
            lexer_consume_token(lexer)
            next_kind := lexer_peek_token(lexer).kind
            lexer^ = saved
            if next_kind == .Double_Colon || (next_kind == .Colon && nesting_depth == 0) { break }
        }
        token := lexer_consume_token(lexer)
        if token.kind == .Open_Brace || (token.kind == .Other && (token.text == "(" || token.text == "[")) {
            nesting_depth += 1
        } else if nesting_depth > 0 && (token.kind == .Close_Brace || (token.kind == .Other && (token.text == ")" || token.text == "]"))) {
            nesting_depth -= 1
        }
        previous_was_dot    = token.text == "."
        previous_token_text = token.text
        if token.kind == .String_Literal {
            strings.write_byte(&builder, '"'); strings.write_string(&builder, token.text); strings.write_byte(&builder, '"')
        } else {
            strings.write_string(&builder, token.text)
        }
    }
    return strings.to_string(builder)
}

is_close_parenthesis_boundary :: proc(kind: Token_Kind, text: string) -> bool {
    return kind == .EOF || (kind == .Other && text == ")")
}

is_list_item_boundary :: proc(kind: Token_Kind, text: string) -> bool {
    return kind == .EOF || kind == .Comma || kind == .Close_Brace || kind == .String_Literal
}

is_parameter_type_boundary :: proc(kind: Token_Kind, text: string) -> bool {
    return kind == .EOF || kind == .Comma || (kind == .Other && (text == ")" || text == "="))
}

is_parameter_default_boundary :: proc(kind: Token_Kind, text: string) -> bool {
    return kind == .EOF || kind == .Comma || (kind == .Other && text == ")")
}

is_return_type_boundary :: proc(kind: Token_Kind, text: string) -> bool {
    return kind == .EOF || kind == .Open_Brace || kind == .Hash || (kind == .Other && text == "-") || (kind == .Identifier && text == "where")
}

number_literal_is_float :: proc(literal: string) -> bool {
    if len(literal) > 1 && literal[0] == '0' && strings.index_byte("bodxzh", literal[1]) != -1 { return false }
    return strings.contains_any(literal, ".eE")
}

lexer_infer_numeric_literal_type :: proc(lexer: ^Lexer) -> string {
    has_float_marker := false
    previous_was_dot := false
    line             := lexer_peek_token(lexer).line
    for {
        peeked := lexer_peek_token(lexer)
        if peeked.kind == .EOF || peeked.line > line || peeked.kind == .Comma { break }
        if peeked.kind == .Other && peeked.text == ";"                        { break }
        if peeked.kind == .Other && peeked.text == "." && previous_was_dot    { has_float_marker = false; break }
        token            := lexer_consume_token(lexer)
        previous_was_dot  = token.kind == .Other && token.text == "."
        if token.kind != .Other { continue }
        if previous_was_dot     { has_float_marker = true; continue }
        if token.text[0] >= '0' && token.text[0] <= '9' {
            switch token.text[len(token.text)-1] {
            case 'i':      return "complex128"
            case 'j', 'k': return "quaternion256"
            }
            has_float_marker ||= number_literal_is_float(token.text)
        }
    }
    return "f64" if has_float_marker else "int"
}

cloned_return_types :: proc(definition: Proc_Definition) -> []string {
    cloned := make([]string, len(definition.returns), context.temp_allocator)
    for return_type, index in definition.returns { cloned[index] = strings.clone(return_type) }
    return cloned
}

lexer_infer_right_hand_side_return_types :: proc(lexer: ^Lexer, local_procs: map[string]Proc_Definition = nil, stop_at_body_brace := false) -> []string {
    infer_one_literal :: proc(lexer: ^Lexer, stop_at_body_brace: bool) -> (type_name: string, consumed_past_value: bool) {
        token := lexer_peek_token(lexer)
        if token.kind == .String_Literal { lexer_skip_right_hand_side_until_comma_or_line(lexer, token.line, stop_at_body_brace); return "string", true }
        if token.kind == .Other && len(token.text) > 0 {
            if token.text[0] >= '0' && token.text[0] <= '9' { return lexer_infer_numeric_literal_type(lexer), false }
            if token.text[0] == '-' || token.text[0] == '+' {
                saved      := lexer^
                lexer_consume_token(lexer)
                after_sign := lexer_peek_token(lexer)
                lexer^      = saved
                if after_sign.kind == .Other && len(after_sign.text) > 0 && after_sign.text[0] >= '0' && after_sign.text[0] <= '9' {
                    return lexer_infer_numeric_literal_type(lexer), false
                }
            }
            if token.text[0] == '\'' { lexer_skip_right_hand_side_until_comma_or_line(lexer, token.line, stop_at_body_brace); return "rune", true }
        }
        if token.kind == .Identifier {
            switch token.text {
            case "true", "false": lexer_skip_right_hand_side_until_comma_or_line(lexer, token.line, stop_at_body_brace); return "bool", true
            case "nil":           lexer_skip_right_hand_side_until_comma_or_line(lexer, token.line, stop_at_body_brace); return "",     true
            }
        }
        return "", false
    }

    first_token := lexer_peek_token(lexer)

    first_type, first_consumed_past := infer_one_literal(lexer, stop_at_body_brace)
    if first_type != "" || first_consumed_past {
        results := make([dynamic]string, context.temp_allocator)
        if first_type != "" { append(&results, first_type) }
        for {
            if lexer_peek_token(lexer).kind != .Comma { break }
            lexer_consume_token(lexer)
            next_type, next_consumed_past := infer_one_literal(lexer, stop_at_body_brace)
            if next_type != "" { append(&results, next_type) } else if !next_consumed_past { break }
        }
        if len(results) == 0 { return nil }
        inferred_types := make([]string, len(results), context.temp_allocator)
        copy(inferred_types, results[:])
        return inferred_types
    }

    is_cast_keyword := first_token.kind == .Identifier && (first_token.text == "cast" || first_token.text == "transmute")
    if is_cast_keyword || (first_token.kind == .Other && first_token.text == "(") {
        saved := lexer^
        if is_cast_keyword { lexer_consume_token(lexer) }
        if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == "(" {
            lexer_consume_token(lexer)
            type_name := lexer_read_type_expression(lexer, is_close_parenthesis_boundary)
            if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == ")" {
                lexer_consume_token(lexer)
                if is_cast_keyword || (lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == "(") {
                    lexer_skip_right_hand_side_until_comma_or_line(lexer, first_token.line, stop_at_body_brace)
                    if type_name == "" { return nil }
                    inferred_types    := make([]string, 1, context.temp_allocator)
                    inferred_types[0]  = type_name
                    return inferred_types
                }
            }
        }
        lexer^ = saved
    }

    if first_token.kind == .Identifier {
        switch first_token.text {
        case "make", "new":
            lexer_consume_token(lexer)
            if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == "(" {
                lexer_consume_token(lexer)
                type_name := lexer_read_type_expression(lexer, proc(kind: Token_Kind, text: string) -> bool {
                    return kind == .EOF || kind == .Comma || (kind == .Other && text == ")")
                })
                lexer_skip_right_hand_side_until_comma_or_line(lexer, first_token.line, stop_at_body_brace)
                if type_name == "" { return nil }
                inferred_types    := make([]string, 1, context.temp_allocator)
                inferred_types[0]  = type_name
                return inferred_types
            }
            lexer_skip_right_hand_side_until_comma_or_line(lexer, first_token.line, stop_at_body_brace)
            return nil
        }
    }

    type_name       := lexer_read_type_expression(lexer, proc(kind: Token_Kind, text: string) -> bool {
        return kind == .EOF || kind == .Open_Brace || kind == .Colon || kind == .Comma ||
               (kind == .Other && (text == "=" || text == "("))
    }, first_token.line)
    token_after_type := lexer_peek_token(lexer)
    lexer_skip_right_hand_side_until_comma_or_line(lexer, first_token.line, stop_at_body_brace)
    if token_after_type.kind == .Other && token_after_type.text == "(" {
        if alias, name, has_dot := split_qualified_name_at_dot(type_name); has_dot {
            if imported_package := imported_package_by_import_alias(alias); imported_package != nil {
                if definition, found := imported_package.procs[name]; found { return cloned_return_types(definition) }
            }
        }
        if definition, found := local_procs[type_name]; found { return cloned_return_types(definition) }
        if definition, found := g_project_symbol_index.project_procs[type_name]; found { return cloned_return_types(definition) }
    }
    if type_name == "" { return nil }
    inferred_types    := make([]string, 1, context.temp_allocator)
    inferred_types[0]  = type_name
    return inferred_types
}

lexer_infer_right_hand_side_first_type :: proc(lexer: ^Lexer, local_procs: map[string]Proc_Definition = nil, stop_at_body_brace := false) -> string {
    returns := lexer_infer_right_hand_side_return_types(lexer, local_procs, stop_at_body_brace)
    if len(returns) == 0 { return "" }
    return returns[0]
}

Procedure_Line_Range :: struct {
    start_line : int,
    end_line   : int,
}

Deferred_Type_Kind :: enum { Chain_Value, Loop_First, Loop_Second }

Deferred_Type :: struct {
    kind       : Deferred_Type_Kind,
    expression : string,
}

Parsed_File_Declarations :: struct {
    file_path                  : string,
    project_structs            : map[string]Struct_Definition,
    project_enums              : map[string]Enum_Definition,
    project_unions             : map[string]Union_Definition,
    project_procs              : map[string]Proc_Definition,
    project_variables          : map[string]string,
    project_variable_locations : map[string]Symbol_Reference,
    project_constants          : map[string]string,
    import_aliases             : map[string]string,
    map_lookup_expressions     : map[string]string,
    deferred_types             : map[string]Deferred_Type,
    procedure_line_ranges      : [dynamic]Procedure_Line_Range,
}

declare_variable :: proc(result: ^Parsed_File_Declarations, name: string, type_name: string, location: Symbol_Reference, constant_value := "") {
    owned_name := strings.clone(name)
    result.project_variables[owned_name]          = type_name
    result.project_variable_locations[owned_name] = location
    if constant_value != "" { result.project_constants[owned_name] = strings.clone(constant_value) }
}

declare_deferred_type :: proc(result: ^Parsed_File_Declarations, name: string, kind: Deferred_Type_Kind, expression: string, location: Symbol_Reference) {
    owned_name := strings.clone(name)
    result.deferred_types[owned_name]             = Deferred_Type{kind = kind, expression = strings.clone(expression)}
    result.project_variable_locations[owned_name] = location
}

token_offset_in_source :: proc(token: Token, source: string) -> int {
    return int(uintptr(raw_data(token.text)) - uintptr(raw_data(source)))
}

consume_tokens_before_offset :: proc(lexer: ^Lexer, end_offset: int) {
    for {
        peeked := lexer_peek_token(lexer)
        if peeked.kind == .EOF || token_offset_in_source(peeked, lexer.source) >= end_offset { return }
        lexer_consume_token(lexer)
    }
}

simple_chain_length :: proc(text: string) -> int {
    if len(text) == 0 || !is_identifier_start_byte(text[0]) { return 0 }
    depth := 0
    index := 0
    for index < len(text) {
        character := text[index]
        if depth > 0 {
            if character == '\n' { return 0 }
            if character == '(' || character == '[' { depth += 1 } else if character == ')' || character == ']' { depth -= 1 }
        } else if character == '(' || character == '[' {
            depth += 1
        } else if !is_identifier_byte(character) && character != '^' && !(character == '.' && index+1 < len(text) && is_identifier_start_byte(text[index+1])) {
            break
        }
        index += 1
    }
    return index if depth == 0 else 0
}

deferred_chain_at :: proc(lexer: ^Lexer) -> string {
    first := lexer_peek_token(lexer)
    if first.kind != .Identifier { return "" }
    switch first.text {
    case "make", "new", "cast", "transmute", "auto_cast", "true", "false", "nil", "proc", "struct", "union", "enum", "map", "bit_set", "distinct", "typeid", "matrix": return ""
    }
    chain_start  := token_offset_in_source(first, lexer.source)
    chain_length := simple_chain_length(lexer.source[chain_start:])
    if chain_length == 0 { return "" }
    rest := strings.trim_left(lexer.source[chain_start+chain_length:], " \t")
    if rest != "" && rest[0] != '\n' && rest[0] != '\r' && rest[0] != ';' && rest[0] != '{' && rest[0] != '}' && !strings.has_prefix(rest, "//") && !strings.has_prefix(rest, "/*") { return "" }
    consume_tokens_before_offset(lexer, chain_start + chain_length)
    return lexer.source[chain_start:chain_start+chain_length]
}

parse_declaration_right_hand_side :: proc(lexer: ^Lexer, name: string, location: Symbol_Reference, result: ^Parsed_File_Declarations) -> (declared_procedure: bool) {
    after := lexer_peek_token(lexer)

    if after.kind == .Identifier {
        switch after.text {
        case "struct":
            lexer_consume_token(lexer)
            struct_definition := parse_struct_definition(lexer, location.file)
            struct_definition.location = location
            result.project_structs[strings.clone(name)] = struct_definition
            return false
        case "enum":
            lexer_consume_token(lexer)
            enum_definition := parse_enum_definition(lexer)
            enum_definition.location = location
            result.project_enums[strings.clone(name)] = enum_definition
            return false
        case "proc":
            lexer_consume_token(lexer)
            procedure_definition := parse_proc_definition(lexer)
            procedure_definition.location = location
            result.project_procs[strings.clone(name)] = procedure_definition
            return true
        case "union":
            lexer_consume_token(lexer)
            union_definition := parse_union_definition(lexer)
            union_definition.location = location
            result.project_unions[strings.clone(name)] = union_definition
            return false
        case "distinct":
            lexer_consume_token(lexer)
            type_name := lexer_read_type_expression(lexer, proc(kind: Token_Kind, text: string) -> bool {
                return kind == .EOF || kind == .Comma || kind == .Open_Brace
            }, after.line)
            if type_name != "" { declare_variable(result, name, type_name, location) }
            return false
        case "true", "false":
            lexer_consume_token(lexer)
            declare_variable(result, name, "bool", location, after.text)
            return false
        }
        right_hand_side_line    := after.line
        right_hand_side_builder := strings.builder_make(context.temp_allocator)
        previous_end    := -1
        for {
            peeked := lexer_peek_token(lexer)
            if peeked.kind == .EOF || peeked.kind == .Open_Brace || peeked.line > right_hand_side_line { break }
            if peeked.kind == .Comma { break }
            token := lexer_consume_token(lexer)
            if previous_end != -1 && token.column > previous_end { strings.write_byte(&right_hand_side_builder, ' ') }
            strings.write_string(&right_hand_side_builder, token.text)
            previous_end = token.column + len(token.text)
        }
        type_name := strings.trim_right(strings.to_string(right_hand_side_builder), " \t")
        if type_name != "" {
            if strings.contains_any(type_name, "+-*/%&|^~<>!") {
                owned_name := strings.clone(name)
                result.project_constants[owned_name]          = strings.clone(type_name)
                result.project_variable_locations[owned_name] = location
            } else {
                declare_variable(result, name, strings.clone(type_name), location)
            }
        }
        return false
    }

    if after.kind == .Hash {
        lexer_consume_token(lexer)
        directive := lexer_peek_token(lexer)
        if directive.kind == .Identifier && (directive.text == "type" || directive.text == "force_inline" || directive.text == "force_no_inline") {
            lexer_consume_token(lexer)
            return parse_declaration_right_hand_side(lexer, name, location, result)
        }
        lexer_skip_rest_of_line(lexer)
        return false
    }

    if after.kind == .String_Literal || after.kind == .Other {
        type_name := lexer_infer_right_hand_side_first_type(lexer, result.project_procs)
        if type_name != "" {
            raw_value : string
            if after.kind == .String_Literal {
                raw_value = after.text
            } else {
                right_hand_side_start := uintptr(raw_data(after.text)) - uintptr(raw_data(lexer.source))
                raw_value = strings.trim_right(lexer.source[right_hand_side_start:lexer.pos], " \t\r\n")
                if newline := strings.index_byte(raw_value, '\n'); newline >= 0 { raw_value = strings.trim_right(raw_value[:newline], " \t\r") }
            }
            declare_variable(result, name, type_name, location, raw_value)
        }
    }
    return false
}

parse_file_declarations :: proc(file_path: string, source: string, outer_scope_procs: map[string]Proc_Definition = nil) -> Parsed_File_Declarations {
    result := Parsed_File_Declarations {
        file_path                  = file_path,
        project_structs            = make(map[string]Struct_Definition),
        project_enums              = make(map[string]Enum_Definition),
        project_unions             = make(map[string]Union_Definition),
        project_procs              = make(map[string]Proc_Definition),
        project_variables          = make(map[string]string),
        project_variable_locations = make(map[string]Symbol_Reference),
        project_constants          = make(map[string]string),
        import_aliases             = make(map[string]string),
        map_lookup_expressions     = make(map[string]string),
        deferred_types             = make(map[string]Deferred_Type),
        procedure_line_ranges      = make([dynamic]Procedure_Line_Range),
    }
    for name, definition in outer_scope_procs { result.project_procs[name] = definition }
    lexer                               := lexer_from_source(source)
    parenthesis_depth                         := 0
    transparent_brace_depth             := 0
    next_open_brace_is_transparent      := false
    opens_when_chain                    := false
    pending_procedure_start_line        := 0
    location                            := Symbol_Reference{file = result.file_path}
    previous_control_keyword            := ""
    walrus_variable_names               := make([dynamic]string, context.temp_allocator)

    for {
        token := lexer_consume_token(&lexer)
        if token.kind == .EOF { break }
        declaration_control_keyword      := previous_control_keyword
        declaration_is_in_control_header := declaration_control_keyword != ""
        previous_control_keyword          = token.text if token.kind == .Identifier && (token.text == "if" || token.text == "switch" || token.text == "when") else ""
        if token.kind == .Open_Brace {
            if next_open_brace_is_transparent {
                transparent_brace_depth += 1
                next_open_brace_is_transparent = false
            } else if close_line, terminated := lexer_skip_balanced_block(&lexer); terminated && pending_procedure_start_line != 0 {
                append(&result.procedure_line_ranges, Procedure_Line_Range{start_line = pending_procedure_start_line, end_line = close_line})
                pending_procedure_start_line = 0
            }
            continue
        }
        if token.kind == .Close_Brace {
            if transparent_brace_depth > 0 { transparent_brace_depth -= 1 }
            continue
        }
        if token.kind == .Hash {
            if lexer_peek_token(&lexer).kind == .Identifier { lexer_consume_token(&lexer) }
            continue
        }
        if token.kind == .Other {
            if token.text == "(" { parenthesis_depth += 1 }
            if token.text == ")" && parenthesis_depth > 0 { parenthesis_depth -= 1 }
            continue
        }
        if token.kind != .Identifier || parenthesis_depth > 0 { continue }

        name            := token.text
        location.line    = token.line
        location.column  = token.column

        switch name {
        case "when": opens_when_chain = true;  next_open_brace_is_transparent = true;             continue
        case "if":   opens_when_chain = false;                                                    continue
        case "else":                           next_open_brace_is_transparent = opens_when_chain; continue
        }

        if is_keyword(name) && name != "for" { continue }

        if name == "for" {
            saved       := lexer
            first_token := lexer_peek_token(&lexer)
            if first_token.kind != .Identifier {
                lexer = saved
                continue
            }
            first_name := lexer_consume_token(&lexer).text

            has_second_name := false
            second_name     := ""
            second_token: Token
            if lexer_peek_token(&lexer).kind == .Comma {
                lexer_consume_token(&lexer)
                second_token = lexer_peek_token(&lexer)
                if second_token.kind != .Identifier {
                    lexer = saved
                    continue
                }
                second_name     = lexer_consume_token(&lexer).text
                has_second_name = true
            }

            in_token := lexer_peek_token(&lexer)
            if in_token.kind != .Identifier || in_token.text != "in" {
                lexer = saved
                continue
            }
            lexer_consume_token(&lexer)

            ranged_token        := lexer_peek_token(&lexer)
            first_type          := ""
            second_type         := ""
            deferred_expression := ""
            if ranged_token.kind == .String_Literal {
                lexer_consume_token(&lexer)
                first_type  = "rune"
                second_type = "int"
            } else if ranged_token.kind == .Other && len(ranged_token.text) > 0 && ranged_token.text[0] >= '0' && ranged_token.text[0] <= '9' {
                lexer_consume_token(&lexer)
                first_type = "int"
            } else if ranged_token.kind == .Identifier {
                chain_start  := token_offset_in_source(ranged_token, lexer.source)
                chain_length := simple_chain_length(lexer.source[chain_start:])
                if chain_length > 0 {
                    consume_tokens_before_offset(&lexer, chain_start + chain_length)
                    if strings.has_prefix(strings.trim_left(lexer.source[chain_start+chain_length:], " \t"), "..") {
                        first_type = "int"
                    } else {
                        deferred_expression = lexer.source[chain_start:chain_start+chain_length]
                    }
                }
            }

            first_location := Symbol_Reference{file = result.file_path, line = first_token.line, column = first_token.column}
            if first_name != "_" {
                if deferred_expression != "" {
                    declare_deferred_type(&result, first_name, .Loop_First, deferred_expression, first_location)
                } else {
                    declare_variable(&result, first_name, first_type, first_location)
                }
            }
            if has_second_name && second_name != "_" {
                second_location := Symbol_Reference{file = result.file_path, line = second_token.line, column = second_token.column}
                if deferred_expression != "" {
                    declare_deferred_type(&result, second_name, .Loop_Second, deferred_expression, second_location)
                } else {
                    declare_variable(&result, second_name, second_type, second_location)
                }
            }
            continue
        }

        if name == "import" {
            peek  := lexer_peek_token(&lexer)
            import_alias, import_path: string
            if peek.kind == .String_Literal {
                lexer_consume_token(&lexer); import_path = peek.text; import_alias = import_alias_from_path(import_path)
            } else if peek.kind == .Identifier || (peek.kind == .Other && peek.text == ".") {
                alias_token := lexer_consume_token(&lexer); import_alias = alias_token.text
                path_token  := lexer_consume_token(&lexer); if path_token.kind == .String_Literal { import_path = path_token.text }
            }
            if import_alias != "_" && import_alias != "" && import_path != "" {
                result.import_aliases[strings.clone(import_alias)] = strings.clone(import_path)
            }
            continue
        }

        if name == "foreign" {
            peek := lexer_peek_token(&lexer)
            if peek.kind == .Identifier && peek.text == "import" {
                lexer_consume_token(&lexer)
                continue
            }
            if peek.kind == .Identifier {
                lexer_consume_token(&lexer)
                peek = lexer_peek_token(&lexer)
            }
            if peek.kind == .Open_Brace {
                lexer_consume_token(&lexer)
                transparent_brace_depth += 1
            }
            continue
        }

        declaration_locations := make([dynamic]Symbol_Reference, context.temp_allocator)
        declaration_names     := make([dynamic]string,     context.temp_allocator)
        append(&declaration_names,     name)
        append(&declaration_locations, location)
        for lexer_peek_token(&lexer).kind == .Comma {
            lexer_consume_token(&lexer)
            next_token := lexer_peek_token(&lexer)
            if next_token.kind != .Identifier { break }
            next_name := lexer_consume_token(&lexer)
            if is_keyword(next_name.text) { break }
            append(&declaration_names,     next_name.text)
            append(&declaration_locations, Symbol_Reference{file = result.file_path, line = next_name.line, column = next_name.column})
        }

        next := lexer_peek_token(&lexer)

        if declaration_control_keyword == "switch" && next.kind == .Identifier && next.text == "in" {
            declare_variable(&result, name, "", location)
            continue
        }

        if next.kind == .Double_Colon {
            lexer_consume_token(&lexer)
            declared_procedure := parse_declaration_right_hand_side(&lexer, declaration_names[0], declaration_locations[0], &result)
            pending_procedure_start_line = declaration_locations[0].line if declared_procedure else 0
            continue
        }

        if next.kind == .Colon {
            pending_procedure_start_line = 0
            lexer_consume_token(&lexer)
            type_token := lexer_peek_token(&lexer)

            if type_token.kind == .Identifier && type_token.text == "for" && len(declaration_names) == 1 {
                lexer_consume_token(&lexer)
                header_start := uintptr(lexer.pos)
                header_end   := uintptr(len(lexer.source))
                for {
                    position_before_peek := lexer.pos
                    peeked := lexer_peek_token(&lexer)
                    if peeked.kind == .EOF { break }
                    if peeked.kind == .Open_Brace {
                        header_end = uintptr(position_before_peek)
                        break
                    }
                    lexer_consume_token(&lexer)
                }
                header_text := strings.trim_space(lexer.source[header_start:header_end])
                owned_name  := strings.clone(declaration_names[0])
                result.project_constants[owned_name]          = fmt.aprintf("%s for %s", owned_name, header_text)
                result.project_variable_locations[owned_name] = declaration_locations[0]
                continue
            }

            if type_token.kind == .Other && type_token.text == "=" {
                lexer_consume_token(&lexer)
                if result.file_path == "" && len(declaration_names) == 1 && declaration_names[0] != "_" {
                    if expression := deferred_chain_at(&lexer); expression != "" {
                        declare_deferred_type(&result, declaration_names[0], .Chain_Value, expression, declaration_locations[0])
                        continue
                    }
                }
                if result.file_path != "" { append(&walrus_variable_names, ..declaration_names[:]) }
                right_hand_side_return_types := lexer_infer_right_hand_side_return_types(&lexer, result.project_procs, declaration_is_in_control_header)
                lookup_expression := ""
                if len(declaration_names) == 2 && len(right_hand_side_return_types) == 1 {
                    lookup_expression = right_hand_side_return_types[0]
                    if semicolon := strings.index_byte(lookup_expression, ';'); semicolon != -1 { lookup_expression = lookup_expression[:semicolon] }
                }
                _, is_map_lookup := split_map_lookup_expression(lookup_expression)
                if len(right_hand_side_return_types) >= len(declaration_names) {
                    for name_index in 0..<len(declaration_names) {
                        if declaration_names[name_index] != "_" {
                            declare_variable(&result, declaration_names[name_index], right_hand_side_return_types[name_index], declaration_locations[name_index])
                        }
                    }
                } else if is_map_lookup {
                    if declaration_names[0] != "_" {
                        owned_name := strings.clone(declaration_names[0])
                        result.map_lookup_expressions[owned_name]     = strings.clone(lookup_expression)
                        result.project_variable_locations[owned_name] = declaration_locations[0]
                    }
                    if declaration_names[1] != "_" { declare_variable(&result, declaration_names[1], "bool", declaration_locations[1]) }
                } else {
                    has_more_values := lexer_peek_token(&lexer).kind == .Comma
                    for name_index in 0..<len(declaration_names) {
                        type_name := ""
                        if name_index == 0 {
                            if has_more_values && len(right_hand_side_return_types) > 0 { type_name = right_hand_side_return_types[0] }
                        } else if lexer_peek_token(&lexer).kind == .Comma {
                            lexer_consume_token(&lexer)
                            type_name = lexer_infer_right_hand_side_first_type(&lexer, result.project_procs, declaration_is_in_control_header)
                        }
                        if declaration_names[name_index] != "_" { declare_variable(&result, declaration_names[name_index], type_name, declaration_locations[name_index]) }
                    }
                }
                continue
            }

            if type_token.kind == .Colon {
                lexer_consume_token(&lexer)
                parse_declaration_right_hand_side(&lexer, declaration_names[0], declaration_locations[0], &result)
                continue
            }

            type_parts := make([dynamic]string, context.temp_allocator)
            start_line := type_token.line
            parenthesis_depth_inner := 0
            for {
                peeked := lexer_peek_token(&lexer)
                if peeked.kind == .EOF || peeked.line > start_line { break }
                if peeked.kind == .Colon && parenthesis_depth_inner == 0 { break }
                if peeked.kind == .Other && peeked.text == "=" && parenthesis_depth_inner == 0 { break }
                if peeked.kind == .Open_Brace || peeked.kind == .Close_Brace || peeked.kind == .Comma { break }
                if peeked.kind == .Other && peeked.text == "(" { parenthesis_depth_inner += 1 }
                if peeked.kind == .Other && peeked.text == ")" && parenthesis_depth_inner > 0 { parenthesis_depth_inner -= 1 }
                part := lexer_consume_token(&lexer)
                if part.text != "" { append(&type_parts, part.text) }
            }
            type_name := strings.join(type_parts[:], "")

            if type_name != "" && !is_keyword(type_name) {
                raw_value : string
                if lexer_peek_token(&lexer).kind == .Colon {
                    lexer_consume_token(&lexer)
                    value_token := lexer_peek_token(&lexer)
                    lexer_skip_rest_of_line(&lexer)
                    if value_token.kind == .String_Literal {
                        raw_value = value_token.text
                    } else if value_token.kind == .Identifier || value_token.kind == .Other {
                        right_hand_side_start := uintptr(raw_data(value_token.text)) - uintptr(raw_data(lexer.source))
                        raw_value = strings.trim_right(lexer.source[right_hand_side_start:lexer.pos], " \t\r\n")
                        if newline := strings.index_byte(raw_value, '\n'); newline >= 0 { raw_value = strings.trim_right(raw_value[:newline], " \t\r") }
                    }
                }
                for name_index in 0..<len(declaration_names) {
                    declare_variable(&result, declaration_names[name_index], type_name, declaration_locations[name_index], raw_value)
                }
            }
        }
    }
    for variable_name in walrus_variable_names {
        type_name, found := result.project_variables[variable_name]
        if !found { continue }
        if procedure_definition, is_procedure := result.project_procs[type_name]; is_procedure {
            result.project_variables[variable_name] = strings.clone(procedure_definition.returns[0]) if len(procedure_definition.returns) > 0 else ""
        }
    }
    return result
}

parse_struct_definition :: proc(lexer: ^Lexer, file_path: string) -> Struct_Definition {
    definition                    := Struct_Definition{fields = make([dynamic]Struct_Field)}
    depth                   := 0
    next_field_is_embedded  := false
    for { token := lexer_consume_token(lexer); if token.kind == .EOF { return definition }; if token.kind == .Open_Brace { depth = 1; break } }

    for depth > 0 {
        token := lexer_consume_token(lexer)
        #partial switch token.kind {
        case .EOF:         return definition
        case .Open_Brace:  depth += 1
        case .Close_Brace: depth -= 1
        case .Hash:        if lexer_peek_token(lexer).kind == .Identifier { lexer_consume_token(lexer) }
        case .Identifier:
            if depth != 1 { continue }
            if token.text == "using" { next_field_is_embedded = true; continue }
            field_tokens := make([dynamic]Token, context.temp_allocator)
            append(&field_tokens, token)
            for lexer_peek_token(lexer).kind == .Comma {
                lexer_consume_token(lexer)
                next := lexer_peek_token(lexer)
                if next.kind != .Identifier { break }
                append(&field_tokens, lexer_consume_token(lexer))
            }
            if lexer_peek_token(lexer).kind != .Colon { continue }
            lexer_consume_token(lexer)

            field_type := lexer_read_type_expression(lexer, is_list_item_boundary)
            if lexer_peek_token(lexer).kind == .Comma { lexer_consume_token(lexer) }

            for field_token in field_tokens {
                append(&definition.fields, Struct_Field{
                    name        = strings.clone(field_token.text),
                    type        = field_type,
                    is_embedded = next_field_is_embedded,
                    location    = {file = file_path, line = field_token.line, column = field_token.column},
                })
            }
            next_field_is_embedded = false
        case:
        }
    }
    return definition
}

parse_enum_definition :: proc(lexer: ^Lexer) -> Enum_Definition {
    definition := Enum_Definition{values = make([dynamic]string)}
    for { token := lexer_consume_token(lexer); if token.kind == .EOF { return definition }; if token.kind == .Open_Brace { break } }
    for {
        token := lexer_consume_token(lexer)
        #partial switch token.kind {
        case .EOF, .Close_Brace: return definition
        case .Identifier:
            append(&definition.values, strings.clone(token.text))
            lexer_read_type_expression(lexer, is_list_item_boundary)
            if lexer_peek_token(lexer).kind == .Comma { lexer_consume_token(lexer) }
        case:
        }
    }
}

parse_union_definition :: proc(lexer: ^Lexer) -> Union_Definition {
    definition := Union_Definition{variants = make([dynamic]string)}
    for { token := lexer_consume_token(lexer); if token.kind == .EOF { return definition }; if token.kind == .Open_Brace { break } }
    for {
        if lexer_peek_token(lexer).kind == .EOF || lexer_peek_token(lexer).kind == .Close_Brace {
            lexer_consume_token(lexer)
            return definition
        }
        variant := lexer_read_type_expression(lexer, is_list_item_boundary)
        if variant != "" { append(&definition.variants, variant) } else if lexer_peek_token(lexer).kind != .Comma { lexer_consume_token(lexer) }
        if lexer_peek_token(lexer).kind == .Comma { lexer_consume_token(lexer) }
    }
}

proc_parameter_list_has_names :: proc(lexer: ^Lexer) -> bool {
    saved := lexer^
    defer lexer^ = saved

    depth := 0
    for {
        token := lexer_consume_token(lexer)
        if token.kind == .EOF { return false }
        if token.kind == .Colon && depth == 0 { return true }
        if token.kind == .Other && token.text == "(" { depth += 1 }
        if token.kind == .Other && token.text == ")" {
            if depth == 0 { return false }
            depth -= 1
        }
    }
}

Named_Parameter :: struct {
    name   : string,
    type   : string,
    line   : int,
    column : int,
}

parse_named_parameter_list :: proc(lexer: ^Lexer) -> [dynamic]Named_Parameter {
    parameters := make([dynamic]Named_Parameter, context.temp_allocator)
    if !proc_parameter_list_has_names(lexer) { return parameters }

    for {
        names             := make([dynamic]Token, context.temp_allocator)
        previous_was_hash := false
        for {
            peeked := lexer_peek_token(lexer)
            if peeked.kind == .EOF || (peeked.kind == .Other && peeked.text == ")") { return parameters }
            if peeked.kind == .Colon { break }
            if peeked.kind == .Identifier && !previous_was_hash && !is_keyword(peeked.text) { append(&names, peeked) }
            previous_was_hash = peeked.kind == .Hash
            lexer_consume_token(lexer)
        }
        lexer_consume_token(lexer)

        type_name := lexer_read_type_expression(lexer, is_parameter_type_boundary)
        if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == "=" {
            lexer_consume_token(lexer)
            default_expression := lexer_read_type_expression(lexer, is_parameter_default_boundary)
            if type_name == "" {
                if brace_index := strings.index_byte(default_expression, '{'); brace_index > 0 {
                    type_name = default_expression[:brace_index]
                } else {
                    type_name = strings.concatenate({":= ", default_expression})
                }
            }
        }
        if type_name != "" {
            for name_token in names { append(&parameters, Named_Parameter{name = name_token.text, type = type_name, line = name_token.line, column = name_token.column}) }
        }

        if lexer_peek_token(lexer).kind == .Comma { lexer_consume_token(lexer) }
    }
}

parse_parameter_type_list :: proc(lexer: ^Lexer) -> [dynamic]string {
    types := make([dynamic]string)
    if proc_parameter_list_has_names(lexer) {
        for parameter in parse_named_parameter_list(lexer) { append(&types, parameter.type) }
        return types
    }
    for {
        type_name := lexer_read_type_expression(lexer, is_parameter_type_boundary)
        if type_name != "" { append(&types, type_name) }
        if lexer_peek_token(lexer).kind != .Comma { return types }
        lexer_consume_token(lexer)
    }
}

parse_proc_definition :: proc(lexer: ^Lexer) -> Proc_Definition {
    definition := Proc_Definition{}

    if lexer_peek_token(lexer).kind == .String_Literal { lexer_consume_token(lexer) }
    if lexer_peek_token(lexer).kind != .Other || lexer_peek_token(lexer).text != "(" { return definition }
    lexer_consume_token(lexer)

    definition.parameters = parse_parameter_type_list(lexer)
    if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == ")" { lexer_consume_token(lexer) }

    if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == "-" {
        lexer_consume_token(lexer)
        if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == ">" { lexer_consume_token(lexer) }

        if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == "(" {
            lexer_consume_token(lexer)
            definition.returns = parse_parameter_type_list(lexer)
            if lexer_peek_token(lexer).kind == .Other && lexer_peek_token(lexer).text == ")" { lexer_consume_token(lexer) }
        } else if return_type := lexer_read_type_expression(lexer, is_return_type_boundary, lexer_peek_token(lexer).line); return_type != "" {
            append(&definition.returns, return_type)
        }
    }

    return definition
}

element_type_of_indexable_type :: proc(type_name: string) -> string {
    stripped := strings.trim_prefix(type_name, "^")
    if _, value_type, is_map := split_map_type_string(stripped); is_map { return value_type }
    if !strings.has_prefix(stripped, "[") { return "" }
    depth := 0
    for index in 0..<len(stripped) {
        switch stripped[index] {
        case '[': depth += 1
        case ']':
            depth -= 1
            if depth == 0 { return stripped[index+1:] }
        }
    }
    return ""
}

find_odin_standard_library_root :: proc() -> (string, bool) {
    if g_odin_root != "" || g_odin_root_lookup_failed { return g_odin_root, g_odin_root != "" }
    g_odin_root_lookup_failed = true

    root: string
    if environment_root, found := os.lookup_env_alloc("ODIN_ROOT", context.temp_allocator); found && environment_root != "" {
        root = environment_root
    } else if state, stdout, _, error := os.process_exec({command = {"odin", "root"}}, context.temp_allocator); error == nil && state.success {
        root = strings.trim_space(string(stdout))
    }
    root = strings.trim_right(root, "/")
    if root == "" { return "", false }

    g_odin_root               = strings.clone(root, g_persistent_allocator)
    g_odin_root_lookup_failed = false
    return g_odin_root, true
}

resolve_import_path_to_directory :: proc(import_path: string, source_directory: string) -> (string, bool) {
    colon := strings.index_byte(import_path, ':')
    if colon == -1 {
        return strings.clone(slashpath.clean(strings.concatenate({source_directory, "/", import_path}, context.temp_allocator), context.temp_allocator)), true
    }
    standard_library_root, found := find_odin_standard_library_root()
    if !found { return "", false }
    return strings.concatenate({standard_library_root, "/", import_path[:colon], "/", import_path[colon+1:]}), true
}

file_is_for_other_platform :: proc(file_name: string) -> bool {
    stem := strings.trim_suffix(file_name, ".odin")
    for {
        underscore := strings.last_index_byte(stem, '_')
        if underscore == -1 { return false }
        suffix := stem[underscore+1:]
        switch suffix {
        case "windows", "linux", "darwin", "freebsd", "openbsd", "netbsd", "haiku", "wasi", "js", "orca", "essence", "freestanding",
             "amd64", "arm64", "i386", "arm32", "wasm32", "wasm64p32", "riscv64":
        case: return false
        }
        if suffix != ODIN_OS_STRING && suffix != ODIN_ARCH_STRING { return true }
        stem = stem[:underscore]
    }
}

follow_type_alias_chain :: proc(aliases: map[string]string, start: string) -> string {
    current := start
    for _ in 0..<100 {
        next, found := aliases[current]
        if !found { break }
        current = next
    }
    return current
}

populate_imported_package :: proc(imported_package: ^Imported_Package, all_declarations: []^Parsed_File_Declarations) {
    context.allocator = virtual.arena_allocator(&imported_package.arena)
    imported_package.structs            = make(map[string]Struct_Definition)
    imported_package.enums              = make(map[string]Enum_Definition)
    imported_package.unions             = make(map[string]Union_Definition)
    imported_package.procs              = make(map[string]Proc_Definition)
    imported_package.variables          = make(map[string]string)
    imported_package.variable_locations = make(map[string]Symbol_Reference)

    typed_names := make(map[string]string, context.temp_allocator)
    for declarations in all_declarations {
        for name, definition in declarations.project_structs           { imported_package.structs[name]            = definition }
        for name, definition in declarations.project_enums             { imported_package.enums[name]              = definition }
        for name, definition in declarations.project_unions            { imported_package.unions[name]             = definition }
        for name, definition in declarations.project_procs             { imported_package.procs[name]              = definition }
        for name, location in declarations.project_variable_locations { imported_package.variable_locations[name] = location }
        for name, type_name in declarations.project_variables    { typed_names[name] = type_name }
    }

    for alias_name, target in typed_names {
        resolved_name := follow_type_alias_chain(typed_names, target)
        location      := imported_package.variable_locations[alias_name]
        if struct_definition, found := imported_package.structs[resolved_name]; found {
            struct_definition.location = location
            imported_package.structs[alias_name] = struct_definition
        } else if enum_definition, found := imported_package.enums[resolved_name]; found {
            enum_definition.location = location
            imported_package.enums[alias_name] = enum_definition
        } else {
            imported_package.variables[alias_name] = resolved_name
        }
    }
}

read_library_package_declarations :: proc(directory: string, arena: ^virtual.Arena, all_declarations: ^[dynamic]^Parsed_File_Declarations) {
    entries, read_error := os.read_all_directory_by_path(directory, context.temp_allocator)
    if read_error != nil { return }
    context.allocator = virtual.arena_allocator(arena)
    for loading_other_platform_files in ([2]bool{true, false}) {
        for entry in entries {
            if entry.type == .Directory || !strings.has_suffix(entry.name, ".odin") || file_is_for_other_platform(entry.name) != loading_other_platform_files { continue }
            full_path := strings.concatenate({directory, "/", entry.name})
            source_bytes, file_error := os.read_entire_file_from_path(full_path, context.temp_allocator)
            if file_error != nil { continue }
            declarations  := new(Parsed_File_Declarations)
            declarations^  = parse_file_declarations(full_path, string(source_bytes))
            append(all_declarations, declarations)
        }
    }
}

load_imported_package :: proc(directory: string) -> ^Imported_Package {
    if existing, found := g_package_by_directory[directory]; found { return existing }

    imported_package := new(Imported_Package, g_persistent_allocator)
    if virtual.arena_init_growing(&imported_package.arena) != nil {
        free(imported_package, g_persistent_allocator)
        return nil
    }

    all_declarations := make([dynamic]^Parsed_File_Declarations, context.temp_allocator)
    for _, file in g_indexed_files {
        if file.is_project_file && file.directory == directory { append(&all_declarations, &file.declarations) }
    }
    if len(all_declarations) == 0 { read_library_package_declarations(directory, &imported_package.arena, &all_declarations) }
    populate_imported_package(imported_package, all_declarations[:])

    g_package_by_directory[strings.clone(directory, g_persistent_allocator)] = imported_package
    return imported_package
}

discard_imported_package :: proc(directory: string) -> bool {
    removed_key, imported_package := delete_key(&g_package_by_directory, directory)
    if imported_package == nil { return false }
    virtual.arena_destroy(&imported_package.arena)
    free(imported_package, g_persistent_allocator)
    delete(removed_key, g_persistent_allocator)
    return true
}

merge_imported_package_into_index :: proc(index: ^Symbol_Index, import_alias: string, package_directory: string) {
    imported_package := load_imported_package(package_directory)
    if imported_package == nil { return }
    if import_alias != "." {
        if existing_directory, already_registered := index.imported_package_directories[import_alias]; already_registered && existing_directory == package_directory { return }
        index.imported_package_directories[strings.clone(import_alias)] = strings.clone(package_directory)
    }

    register_or_track_import_conflict :: proc(
        index        : ^Symbol_Index,
        import_alias : string,
        package_directory  : string,
        name         : string,
        imported     : ^map[string]$Definition,
        definition         : Definition,
        sources      : ^map[string]string,
        conflicts    : ^map[string][dynamic]string,
        project      : map[string]Definition,
    ) {
        if name in project { return }
        if name not_in imported^ {
            imported^[name] = definition
            sources^[strings.clone(name)] = strings.clone(import_alias)
            return
        }
        existing_source := sources^[name]
        existing_directory, directory_known := index.imported_package_directories[existing_source]
        if directory_known && existing_directory == package_directory { return }
        if name not_in conflicts^ {
            conflicts^[strings.clone(name)] = make([dynamic]string)
            append(&conflicts^[name], strings.clone(existing_source))
            append(&conflicts^[name], strings.clone(import_alias))
        } else {
            already_listed := false
            for listed_alias in conflicts^[name] { if listed_alias == import_alias { already_listed = true; break } }
            if !already_listed { append(&conflicts^[name], strings.clone(import_alias)) }
        }
    }

    for name, definition in imported_package.structs {
        register_or_track_import_conflict(index, import_alias, package_directory, name, &index.all_imported_structs, definition, &index.imported_struct_origin_alias, &index.imported_struct_conflicts, index.project_structs)
    }
    for name, definition in imported_package.enums {
        register_or_track_import_conflict(index, import_alias, package_directory, name, &index.all_imported_enums, definition, &index.imported_enum_origin_alias, &index.imported_enum_conflicts, index.project_enums)
    }
}

rebuild_import_index :: proc() {
    index := &g_project_symbol_index
    virtual.arena_free_all(&g_import_index_arena)
    context.allocator = virtual.arena_allocator(&g_import_index_arena)

    index.import_aliases                = make(map[string]string)
    index.imported_package_directories         = make(map[string]string)
    index.all_imported_structs          = make(map[string]Struct_Definition)
    index.all_imported_enums            = make(map[string]Enum_Definition)
    index.imported_struct_origin_alias  = make(map[string]string)
    index.imported_enum_origin_alias    = make(map[string]string)
    index.imported_struct_conflicts     = make(map[string][dynamic]string)
    index.imported_enum_conflicts       = make(map[string][dynamic]string)

    for _, file in g_indexed_files {
        if !file.is_project_file { continue }
        for import_alias, import_path in file.declarations.import_aliases {
            package_directory, resolved := file.import_package_directories[import_alias]
            if !resolved { continue }
            if import_alias not_in index.import_aliases { index.import_aliases[strings.clone(import_alias)] = strings.clone(import_path) }
            merge_imported_package_into_index(index, import_alias, package_directory)
        }
    }
}

directory_name_is_hidden :: proc(name: string) -> bool {
    return len(name) > 0 && name[0] == '.'
}

set_project_symbol :: proc(symbols: ^map[string]$Value, name: string, value: Value) {
    if name in symbols^ { symbols^[name] = value } else { symbols^[strings.clone(name, g_persistent_allocator)] = value }
}

remove_project_symbol :: proc(symbols: ^map[string]$Value, name: string) {
    removed_key, _ := delete_key(symbols, name)
    delete(removed_key, g_persistent_allocator)
}

merge_file_into_project_index :: proc(file: ^Indexed_File) {
    index        := &g_project_symbol_index
    declarations := &file.declarations
    for name, definition      in declarations.project_structs            { set_project_symbol(&index.project_structs,            name, definition)      }
    for name, definition      in declarations.project_enums              { set_project_symbol(&index.project_enums,              name, definition)      }
    for name, definition      in declarations.project_unions             { set_project_symbol(&index.project_unions,             name, definition)      }
    for name, definition      in declarations.project_procs              { set_project_symbol(&index.project_procs,              name, definition)      }
    for name, type_name in declarations.project_variables          { set_project_symbol(&index.project_variables,          name, type_name) }
    for name, location  in declarations.project_variable_locations { set_project_symbol(&index.project_variable_locations, name, location)  }
    for name, value     in declarations.project_constants          { set_project_symbol(&index.project_constants,          name, value)     }
}

remove_file_from_project_index :: proc(file: ^Indexed_File) {
    index := &g_project_symbol_index
    for name in file.declarations.project_structs { if existing, found := index.project_structs[name]; found && existing.location.file == file.path { remove_project_symbol(&index.project_structs, name) } }
    for name in file.declarations.project_enums   { if existing, found := index.project_enums[name];   found && existing.location.file == file.path { remove_project_symbol(&index.project_enums,   name) } }
    for name in file.declarations.project_unions  { if existing, found := index.project_unions[name];  found && existing.location.file == file.path { remove_project_symbol(&index.project_unions,  name) } }
    for name in file.declarations.project_procs   { if existing, found := index.project_procs[name];   found && existing.location.file == file.path { remove_project_symbol(&index.project_procs,   name) } }
    for name in file.declarations.project_variable_locations {
        if existing, found := index.project_variable_locations[name]; !found || existing.file != file.path { continue }
        remove_project_symbol(&index.project_variable_locations, name)
        remove_project_symbol(&index.project_variables,          name)
        remove_project_symbol(&index.project_constants,          name)
    }
}

string_maps_equal :: proc(left: map[string]string, right: map[string]string) -> bool {
    if len(left) != len(right) { return false }
    for key, value in left { if other, found := right[key]; !found || other != value { return false } }
    return true
}

index_file_source :: proc(file_path: string, source: string, retain_source: bool) -> (imports_changed: bool) {
    content_hash := xxhash.XXH64(transmute([]u8)source, 0)
    existing     := g_indexed_files[file_path]
    if existing != nil && existing.content_hash == content_hash {
        if retain_source && existing.source == "" { existing.source = strings.clone(source, virtual.arena_allocator(&existing.arena)) }
        return false
    }

    file := new(Indexed_File, g_persistent_allocator)
    if virtual.arena_init_growing(&file.arena) != nil {
        free(file, g_persistent_allocator)
        return false
    }
    file.path            = existing.path if existing != nil else strings.clone(file_path, g_persistent_allocator)
    file.content_hash    = content_hash
    file.is_project_file = strings.has_prefix(file.path, g_project_root_prefix)

    saved_allocator  := context.allocator
    context.allocator = virtual.arena_allocator(&file.arena)
    file.directory           = path_parent_directory(file.path)
    file.declarations        = parse_file_declarations(file.path, source)
    file.import_package_directories = make(map[string]string)
    for import_alias, import_path in file.declarations.import_aliases {
        if package_directory, resolved := resolve_import_path_to_directory(import_path, file.directory); resolved { file.import_package_directories[import_alias] = package_directory }
    }
    if retain_source { file.source = strings.clone(source) }
    context.allocator = saved_allocator

    if file.is_project_file {
        imports_changed = existing == nil ? len(file.import_package_directories) > 0 : !string_maps_equal(existing.import_package_directories, file.import_package_directories)
        if discard_imported_package(file.directory) { imports_changed = true }
    }
    if existing != nil {
        if file.is_project_file { remove_file_from_project_index(existing) }
        virtual.arena_destroy(&existing.arena)
        free(existing, g_persistent_allocator)
    }
    g_indexed_files[file.path] = file
    if file.is_project_file {
        merge_file_into_project_index(file)
    } else {
        for _, package_directory in file.import_package_directories { load_imported_package(package_directory) }
    }
    return
}

scan_project_directory_tree :: proc(project_root: string) {
    pending_directories := make([dynamic]string)
    append(&pending_directories, strings.clone(project_root))
    for len(pending_directories) > 0 {
        current_directory := pop(&pending_directories)
        entries, read_error := os.read_all_directory_by_path(current_directory, context.temp_allocator)
        if read_error == nil {
            for entry in entries {
                if entry.type == .Directory {
                    if !directory_name_is_hidden(entry.name) { append(&pending_directories, strings.concatenate({current_directory, "/", entry.name})) }
                    continue
                }
                if !strings.has_suffix(entry.name, ".odin") { continue }
                full_path := strings.concatenate({current_directory, "/", entry.name}, context.temp_allocator)
                if source_bytes, file_error := os.read_entire_file_from_path(full_path, context.temp_allocator); file_error == nil {
                    index_file_source(full_path, string(source_bytes), false)
                }
            }
        }
        delete(current_directory)
        free_all(context.temp_allocator)
    }
    delete(pending_directories)
}

build_symbol_index :: proc(project_root: string) {
    fmt.eprintfln("index build begin  root=%s", project_root)

    index := &g_project_symbol_index
    index.project_structs            = make(map[string]Struct_Definition)
    index.project_enums              = make(map[string]Enum_Definition)
    index.project_unions             = make(map[string]Union_Definition)
    index.project_procs              = make(map[string]Proc_Definition)
    index.project_variables          = make(map[string]string)
    index.project_variable_locations = make(map[string]Symbol_Reference)
    index.project_constants          = make(map[string]string)
    g_indexed_files                  = make(map[string]^Indexed_File)
    g_package_by_directory           = make(map[string]^Imported_Package)
    if virtual.arena_init_growing(&g_import_index_arena) != nil { fmt.eprintfln("out of memory"); os.exit(1) }

    scan_project_directory_tree(project_root)
    rebuild_import_index()
    free_all(context.temp_allocator)

    fmt.eprintfln("index build complete root=%s", project_root)
}

directory_is_indexed :: proc(directory: string) -> bool {
    if directory in g_package_by_directory { return true }
    for _, file in g_indexed_files { if file.directory == directory { return true } }
    return false
}

path_parent_directory :: proc(file_path: string, allocator := context.allocator) -> string {
    for index := len(file_path)-1; index >= 0; index -= 1 {
        if file_path[index] == '/' {
            if index == 0 { return strings.clone("/", allocator) }
            return strings.clone(file_path[:index], allocator)
        }
    }
    return strings.clone(".", allocator)
}

path_basename :: proc(path: string) -> string {
    for index := len(path)-1; index >= 0; index -= 1 {
        if path[index] == '/' { return path[index+1:] }
    }
    return path
}

source_line_range :: proc(source: string, start_line: int, end_line: int) -> string {
    remaining := source
    for _ in 1..<start_line {
        newline := strings.index_byte(remaining, '\n')
        if newline == -1 { return "" }
        remaining = remaining[newline+1:]
    }
    range_length := 0
    for _ in start_line..=end_line {
        newline := strings.index_byte(remaining[range_length:], '\n')
        if newline == -1 { return remaining }
        range_length += newline + 1
    }
    return remaining[:range_length-1]
}

extract_enclosing_procedure :: proc(file: ^Indexed_File, cursor_line: int) -> (procedure_source: string, cursor_line_offset: int, procedure_start_line: int) {
    if file == nil || file.source == "" { return "", 0, cursor_line }
    for line_range in file.declarations.procedure_line_ranges {
        if cursor_line < line_range.start_line || cursor_line > line_range.end_line { continue }
        return source_line_range(file.source, line_range.start_line, line_range.end_line), cursor_line - line_range.start_line, line_range.start_line
    }
    return "", 0, cursor_line
}

split_qualified_name_at_dot :: proc(name: string) -> (before, after: string, found: bool) {
    for index := 0; index < len(name); index += 1 {
        if name[index] == '.' { return name[:index], name[index+1:], true }
    }
    return "", "", false
}

split_map_lookup_expression :: proc(expression: string) -> (container: string, ok: bool) {
    open_bracket := strings.index_byte(expression, '[')
    if open_bracket <= 0 || !strings.has_suffix(expression, "]") { return "", false }
    container = expression[:open_bracket]
    if strings.contains_any(container, " \t()[]&*^") { return "", false }
    if strings.index_byte(expression[open_bracket:], ':') != -1 { return "", false }
    return container, true
}

split_map_type_string :: proc(type_string: string) -> (key_type, value_type: string, ok: bool) {
    if !strings.has_prefix(type_string, "map[") { return "", "", false }
    depth := 1
    for index := 4; index < len(type_string); index += 1 {
        switch type_string[index] {
        case '[': depth += 1
        case ']':
            depth -= 1
            if depth == 0 {
                key_type   = type_string[4:index]
                value_type = type_string[index+1:]
                if key_type == "" || value_type == "" { return "", "", false }
                return key_type, value_type, true
            }
        }
    }
    return "", "", false
}

imported_package_directory :: proc(import_alias: string) -> (string, bool) {
    if g_request_file != nil {
        if package_directory, found := g_request_file.import_package_directories[import_alias]; found { return package_directory, true }
    }
    package_directory, found := g_project_symbol_index.imported_package_directories[import_alias]
    return package_directory, found
}

imported_package_by_import_alias :: proc(import_alias: string) -> ^Imported_Package {
    package_directory, found := imported_package_directory(import_alias)
    if !found { return nil }
    return g_package_by_directory[package_directory]
}

local_scope_find_struct :: proc(scope: Local_Scope, name: string) -> (definition: Struct_Definition, line_offset: int, found: bool) {
    for block in scope.blocks { if definition, ok := block.declarations.project_structs[name]; ok { return definition, block.line_offset, true } }
    return {}, 0, false
}

local_scope_find_enum :: proc(scope: Local_Scope, name: string) -> (definition: Enum_Definition, line_offset: int, found: bool) {
    for block in scope.blocks { if definition, ok := block.declarations.project_enums[name]; ok { return definition, block.line_offset, true } }
    return {}, 0, false
}

local_scope_find_union :: proc(scope: Local_Scope, name: string) -> (definition: Union_Definition, line_offset: int, found: bool) {
    for block in scope.blocks { if definition, ok := block.declarations.project_unions[name]; ok { return definition, block.line_offset, true } }
    return {}, 0, false
}

local_scope_find_proc :: proc(scope: Local_Scope, name: string) -> (definition: Proc_Definition, line_offset: int, found: bool) {
    if definition, ok := scope.procs[name]; ok { return definition, 0, true }
    return {}, 0, false
}

local_scope_find_variable_type :: proc(scope: Local_Scope, name: string, remaining_hops := 8) -> (string, bool) {
    for block in scope.blocks {
        for parameter in block.parameters { if parameter.name == name { return parameter.type, true } }
        if type_name, found := block.declarations.project_variables[name]; found { return type_name, true }
        if lookup_expression, found := block.declarations.map_lookup_expressions[name]; found {
            if remaining_hops == 0 { return "", true }
            container, _ := split_map_lookup_expression(lookup_expression)
            container_type := resolve_dot_chain_to_final_type(container, scope, remaining_hops - 1)
            if _, value_type, is_map := split_map_type_string(container_type); is_map { return value_type, true }
            return "", true
        }
        if deferred, found := block.declarations.deferred_types[name]; found {
            if remaining_hops == 0 { return "", true }
            return resolve_deferred_type(deferred, scope, remaining_hops - 1), true
        }
    }
    return "", false
}

resolve_deferred_type :: proc(deferred: Deferred_Type, scope: Local_Scope, remaining_hops: int) -> string {
    resolved := resolve_dot_chain_to_final_type(deferred.expression, scope, remaining_hops)
    if deferred.kind == .Chain_Value { return resolved }
    is_first := deferred.kind == .Loop_First
    if resolved == "string" { return "rune" if is_first else "int" }
    if key_type, value_type, is_map := split_map_type_string(strings.trim_prefix(resolved, "^")); is_map { return key_type if is_first else value_type }
    if element_type := element_type_of_indexable_type(resolved); element_type != "" { return element_type if is_first else "int" }
    if _, is_enum := find_type_definition(resolved, scope).(Enum_Definition); is_enum && is_first { return resolved }
    return ""
}

local_scope_find_variable_location :: proc(scope: Local_Scope, name: string) -> (location: Symbol_Reference, line_offset: int, found: bool) {
    for block in scope.blocks {
        for parameter in block.parameters {
            if parameter.name == name { return Symbol_Reference{line = parameter.line, column = parameter.column}, 0, true }
        }
        if location, ok := block.declarations.project_variable_locations[name]; ok { return location, block.line_offset, true }
    }
    return {}, 0, false
}

local_scope_find_constant :: proc(scope: Local_Scope, name: string) -> (string, bool) {
    for block in scope.blocks { if value, found := block.declarations.project_constants[name]; found { return value, true } }
    return "", false
}

split_dot_chain :: proc(dot_chain: string) -> []string {
    segments      := make([dynamic]string, context.temp_allocator)
    depth         := 0
    segment_start := 0
    for index in 0..<len(dot_chain) {
        switch dot_chain[index] {
        case '(', '[': depth += 1
        case ')', ']': depth -= 1
        case '.':
            if depth == 0 { append(&segments, dot_chain[segment_start:index]); segment_start = index + 1 }
        }
    }
    append(&segments, dot_chain[segment_start:])
    return segments[:]
}

split_chain_segment :: proc(segment: string) -> (base_name: string, suffix: string) {
    for index in 0..<len(segment) {
        if segment[index] == '(' || segment[index] == '[' { return segment[:index], segment[index:] }
    }
    return segment, ""
}

bracket_group_length :: proc(text: string) -> int {
    depth := 0
    for index in 0..<len(text) {
        switch text[index] {
        case '(', '[': depth += 1
        case ')', ']':
            depth -= 1
            if depth == 0 { return index + 1 }
        }
    }
    return len(text)
}

apply_chain_suffix :: proc(type_name: string, suffix: string) -> string {
    current_type := type_name
    remaining    := suffix
    for current_type != "" && remaining != "" {
        current_type = element_type_of_indexable_type(current_type) if remaining[0] == '[' else ""
        remaining    = remaining[bracket_group_length(remaining):]
    }
    return current_type
}

return_type_of_called_proc :: proc(called_proc_name: string, local_scope: Maybe(Local_Scope)) -> string {
    switch called_proc_name {
    case "len", "cap", "size_of", "align_of", "offset_of": return "int"
    case "bool", "b8", "b16", "b32", "b64", "int", "uint", "uintptr", "rune", "byte", "string", "cstring", "rawptr", "typeid", "any",
         "i8", "i16", "i32", "i64", "i128", "u8", "u16", "u32", "u64", "u128", "f16", "f32", "f64",
         "complex32", "complex64", "complex128", "quaternion64", "quaternion128", "quaternion256": return called_proc_name
    }
    if scope, has_scope := local_scope.?; has_scope {
        if definition, _, found := local_scope_find_proc(scope, called_proc_name); found { return definition.returns[0] if len(definition.returns) > 0 else "" }
    }
    if definition, found := g_project_symbol_index.project_procs[called_proc_name]; found { return definition.returns[0] if len(definition.returns) > 0 else "" }
    if find_type_definition(called_proc_name, local_scope) != nil { return called_proc_name }
    return ""
}

type_of_named_symbol :: proc(name: string, local_scope: Maybe(Local_Scope), remaining_hops: int) -> string {
    if scope, has_scope := local_scope.?; has_scope {
        for parameter in scope.parameters { if parameter.name == name { return parameter.type } }
        if _, _, found := local_scope_find_struct(scope, name); found { return name }
        if _, _, found := local_scope_find_enum(scope, name);   found { return name }
        if type_name, found := local_scope_find_variable_type(scope, name, remaining_hops); found { return type_name }
    }
    if name in g_project_symbol_index.project_structs               { return name }
    if name in g_project_symbol_index.project_enums                 { return name }
    if name in g_project_symbol_index.imported_struct_conflicts     { return ""   }
    if name in g_project_symbol_index.all_imported_structs          { return name }
    if name in g_project_symbol_index.imported_enum_conflicts       { return ""   }
    if name in g_project_symbol_index.all_imported_enums            { return name }
    if type_name, ok := g_project_symbol_index.project_variables[name]; ok { return type_name }
    return ""
}

resolve_dot_chain_head_to_type_name :: proc(segment: string, local_scope: Maybe(Local_Scope) = nil, remaining_hops := 8) -> string {
    name, suffix := split_chain_segment(segment)
    if !strings.has_prefix(suffix, "(") { return apply_chain_suffix(type_of_named_symbol(name, local_scope, remaining_hops), suffix) }
    return apply_chain_suffix(return_type_of_called_proc(name, local_scope), suffix[bracket_group_length(suffix):])
}

find_qualified_symbol_in_procedure_source :: proc(enclosing_procedure_source: string, symbol: string) -> string {
    source := enclosing_procedure_source
    for line in strings.split_lines_iterator(&source) {
        search_offset := 0
        for {
            match_offset := strings.index(line[search_offset:], symbol)
            if match_offset == -1 { break }
            absolute_offset := search_offset + match_offset
            dot_offset      := absolute_offset - 1
            if dot_offset < 0 || line[dot_offset] != '.' { search_offset = absolute_offset + 1; continue }
            alias_end   := dot_offset
            alias_start := alias_end - 1
            for alias_start > 0 && is_identifier_byte(line[alias_start-1]) { alias_start -= 1 }
            import_alias := line[alias_start:alias_end]
            if _, ok := imported_package_directory(import_alias); ok {
                return strings.concatenate({import_alias, ".", symbol}, context.temp_allocator)
            }
            search_offset = absolute_offset + 1
        }
    }
    return ""
}

format_struct :: proc(name: string, definition: Struct_Definition) -> string {
    max_field_name_len := 0
    for field in definition.fields { if len(field.name) > max_field_name_len { max_field_name_len = len(field.name) } }
    builder := strings.builder_make()
    strings.write_string(&builder, name); strings.write_string(&builder, " struct\n")
    for field in definition.fields {
        strings.write_string(&builder, g_indent_spaces)
        strings.write_string(&builder, field.name)
        for _ in 0..<max_field_name_len-len(field.name) { strings.write_byte(&builder, ' ') }
        strings.write_byte(&builder, ' ')
        strings.write_string(&builder, field.type); strings.write_byte(&builder, '\n')
    }
    return strings.to_string(builder)
}

format_labeled_list :: proc(name: string, label: string, items: []string) -> string {
    builder := strings.builder_make()
    strings.write_string(&builder, name); strings.write_string(&builder, " "); strings.write_string(&builder, label); strings.write_byte(&builder, '\n')
    for item in items {
        strings.write_string(&builder, g_indent_spaces); strings.write_string(&builder, item); strings.write_byte(&builder, '\n')
    }
    return strings.to_string(builder)
}

format_proc :: proc(name: string, definition: Proc_Definition) -> string {
    builder := strings.builder_make()
    strings.write_string(&builder, name); strings.write_string(&builder, " proc")
    for parameter in definition.parameters {
        strings.write_byte(&builder, '\n'); strings.write_string(&builder, g_indent_spaces)
        strings.write_string(&builder, "<- "); strings.write_string(&builder, parameter)
    }
    for return_type in definition.returns {
        strings.write_byte(&builder, '\n'); strings.write_string(&builder, g_indent_spaces)
        strings.write_string(&builder, "-> "); strings.write_string(&builder, return_type)
    }
    return strings.to_string(builder)
}

proc_signature_summary :: proc(definition: Proc_Definition) -> string {
    parameters := strings.join(definition.parameters[:], ", ")
    if len(definition.returns) == 0 { return fmt.tprintf("(%s)", parameters) }
    return fmt.tprintf("(%s) -> %s", parameters, strings.join(definition.returns[:], ", "))
}

hover_text_for_type_name :: proc(type_name: string) -> string {
    lookup := strings.trim_prefix(type_name, "^")
    if definition, found := g_project_symbol_index.project_structs[lookup];       found { return format_struct(type_name, definition) }
    if definition, found := g_project_symbol_index.project_enums[lookup];         found { return format_labeled_list(type_name, "enum", definition.values[:])   }
    if definition, found := g_project_symbol_index.project_unions[lookup];        found { return format_labeled_list(type_name, "union", definition.variants[:]) }
    if definition, found := g_project_symbol_index.all_imported_structs[lookup];  found { return format_struct(type_name, definition) }
    if definition, found := g_project_symbol_index.all_imported_enums[lookup];    found { return format_labeled_list(type_name, "enum", definition.values[:])   }
    if import_alias, member_name, has_dot := split_qualified_name_at_dot(lookup); has_dot {
        if imported_package := imported_package_by_import_alias(import_alias); imported_package != nil {
            if definition, found := imported_package.structs[member_name];            found { return format_struct(type_name, definition)                  }
            if definition, found := imported_package.enums[member_name];              found { return format_labeled_list(type_name, "enum", definition.values[:])     }
            if definition, found := imported_package.unions[member_name];             found { return format_labeled_list(type_name, "union", definition.variants[:])   }
            if definition, found := imported_package.procs[member_name];              found { return format_proc(type_name, definition)                    }
            if alias_type, found := imported_package.variables[member_name];    found { return fmt.tprintf("%s %s", type_name, alias_type)     }
        }
    }
    return ""
}

hover_text_for_typed_symbol :: proc(symbol: string, type_name: string) -> string {
    if type_name == "" { return symbol }
    if hover_text := hover_text_for_type_name(type_name); hover_text != "" { return hover_text }
    return fmt.tprintf("%s %s", symbol, type_name)
}

hover_text_for_package_member :: proc(import_alias: string, member_name: string) -> string {
    imported_package := imported_package_by_import_alias(import_alias)
    if imported_package == nil { return "" }
    if definition, found := imported_package.procs[member_name];   found { return format_proc(member_name, definition)   }
    if definition, found := imported_package.structs[member_name]; found { return format_struct(member_name, definition) }
    if definition, found := imported_package.enums[member_name];   found { return format_labeled_list(member_name, "enum", definition.values[:])   }
    if definition, found := imported_package.unions[member_name];  found { return format_labeled_list(member_name, "union", definition.variants[:]) }
    if type_name, found := imported_package.variables[member_name]; found { return hover_text_for_typed_symbol(member_name, type_name) }
    return ""
}

hover_text_for_symbol :: proc(symbol: string, dot_chain: string, enclosing_procedure_source: string, cursor_line_offset: int) -> string {
    local_scope: Maybe(Local_Scope)
    if scope, ok := parse_local_scope_from_enclosing_procedure_source(enclosing_procedure_source, cursor_line_offset); ok { local_scope = scope }

    if dot_chain != "" {
        if _, is_import_alias := imported_package_directory(dot_chain); is_import_alias && strings.index_byte(dot_chain, '.') == -1 {
            return hover_text_for_package_member(dot_chain, symbol)
        }
        current_type := resolve_dot_chain_to_final_type(dot_chain, local_scope)
        if current_type == "" { return "" }
        if field_type, found := find_field_type_within_type_name(current_type, symbol, local_scope); found { return hover_text_for_typed_symbol(symbol, field_type) }
        return ""
    }

    if scope, has_scope := local_scope.?; has_scope {
        for parameter in scope.parameters { if parameter.name == symbol { return hover_text_for_typed_symbol(symbol, parameter.type) } }
        if definition, _, found := local_scope_find_struct(scope, symbol); found { return format_struct(symbol, definition) }
        if definition, _, found := local_scope_find_enum(scope, symbol);   found { return format_labeled_list(symbol, "enum", definition.values[:])   }
        if definition, _, found := local_scope_find_union(scope, symbol);  found { return format_labeled_list(symbol, "union", definition.variants[:]) }
        if definition, _, found := local_scope_find_proc(scope, symbol);   found { return format_proc(symbol, definition)   }
        if constant_value, found := local_scope_find_constant(scope, symbol); found { return constant_value }
        if type_name, found := local_scope_find_variable_type(scope, symbol); found { return hover_text_for_typed_symbol(symbol, type_name) }
    }

    if definition, ok := g_project_symbol_index.project_structs[symbol]; ok { return format_struct(symbol, definition) }
    if definition, ok := g_project_symbol_index.project_enums[symbol];   ok { return format_labeled_list(symbol, "enum", definition.values[:])   }
    if definition, ok := g_project_symbol_index.project_unions[symbol];  ok { return format_labeled_list(symbol, "union", definition.variants[:]) }
    if definition, ok := g_project_symbol_index.project_procs[symbol];   ok { return format_proc(symbol, definition)   }

    if symbol in g_project_symbol_index.imported_struct_conflicts || symbol in g_project_symbol_index.imported_enum_conflicts {
        if qualified := find_qualified_symbol_in_procedure_source(enclosing_procedure_source, symbol); qualified != "" {
            if hover_text := hover_text_for_type_name(qualified); hover_text != "" { return hover_text }
        }
        conflicts := g_project_symbol_index.imported_struct_conflicts[symbol]
        if len(conflicts) == 0 { conflicts = g_project_symbol_index.imported_enum_conflicts[symbol] }
        return fmt.tprintf("%s: ambiguous (defined in %s)", symbol, strings.join(conflicts[:], ", "))
    }
    if definition, ok := g_project_symbol_index.all_imported_structs[symbol]; ok { return format_struct(symbol, definition) }
    if definition, ok := g_project_symbol_index.all_imported_enums[symbol];   ok { return format_labeled_list(symbol, "enum", definition.values[:]) }

    if qualified := find_qualified_symbol_in_procedure_source(enclosing_procedure_source, symbol); qualified != "" {
        if hover_text := hover_text_for_type_name(qualified); hover_text != "" { return hover_text }
    }

    if constant_value, ok := g_project_symbol_index.project_constants[symbol]; ok { return constant_value }
    if type_name, ok := g_project_symbol_index.project_variables[symbol]; ok { return hover_text_for_typed_symbol(symbol, type_name) }

    return ""
}

package_lookup_location :: proc(imported_package: ^Imported_Package, name: string) -> (file: string, line: int, column: int, ok: bool) {
    if definition, found := imported_package.procs[name];             found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := imported_package.structs[name];           found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := imported_package.enums[name];             found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := imported_package.unions[name];            found { location := definition.location; return location.file, location.line, location.column, true }
    if location, found := imported_package.variable_locations[name];  found { return location.file, location.line, location.column, true }
    return "", 0, 0, false
}

find_symbol_definition_location :: proc(symbol: string, dot_chain: string, enclosing_procedure_source: string, current_file: string, cursor_line_offset: int, procedure_start_line: int) -> (file: string, line: int, column: int, ok: bool) {
    local_scope: Maybe(Local_Scope)
    if scope, scope_ok := parse_local_scope_from_enclosing_procedure_source(enclosing_procedure_source, cursor_line_offset); scope_ok { local_scope = scope }

    if dot_chain != "" {
        if _, is_import_alias := imported_package_directory(dot_chain); is_import_alias && strings.index_byte(dot_chain, '.') == -1 {
            if imported_package := imported_package_by_import_alias(dot_chain); imported_package != nil {
                if file, line, column, found := package_lookup_location(imported_package, symbol); found { return file, line, column, true }
            }
            return "", 0, 0, false
        }
        #partial switch definition in find_type_definition(resolve_dot_chain_to_final_type(dot_chain, local_scope), local_scope) {
        case Struct_Definition:
            if field, found := find_struct_field(definition, symbol, local_scope); found && field.location.file != "" { return field.location.file, field.location.line, field.location.column, true }
        case Enum_Definition:
            if definition.location.file != "" { return definition.location.file, definition.location.line, definition.location.column, true }
        }
        return "", 0, 0, false
    }

    if scope, has_scope := local_scope.?; has_scope {
        for parameter in scope.parameters {
            if parameter.name != symbol { continue }
            return current_file, procedure_start_line + parameter.line - 1, parameter.column, true
        }
        if definition, offset, found := local_scope_find_struct(scope, symbol); found { return current_file, procedure_start_line + (definition.location.line + offset) - 1, definition.location.column, true }
        if definition, offset, found := local_scope_find_enum(scope, symbol);   found { return current_file, procedure_start_line + (definition.location.line + offset) - 1, definition.location.column, true }
        if definition, offset, found := local_scope_find_union(scope, symbol);  found { return current_file, procedure_start_line + (definition.location.line + offset) - 1, definition.location.column, true }
        if definition, offset, found := local_scope_find_proc(scope, symbol);   found { return current_file, procedure_start_line + (definition.location.line + offset) - 1, definition.location.column, true }
        if location, offset, found := local_scope_find_variable_location(scope, symbol); found { return current_file, procedure_start_line + (location.line + offset) - 1, location.column, true }
    }

    if definition, found := g_project_symbol_index.project_structs[symbol];             found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := g_project_symbol_index.project_enums[symbol];               found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := g_project_symbol_index.project_unions[symbol];              found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := g_project_symbol_index.project_procs[symbol];               found { location := definition.location; return location.file, location.line, location.column, true }
    if location, found := g_project_symbol_index.project_variable_locations[symbol];   found { return location.file, location.line, location.column, true }
    if symbol in g_project_symbol_index.imported_struct_conflicts { return "", 0, 0, false }
    if symbol in g_project_symbol_index.imported_enum_conflicts   { return "", 0, 0, false }
    if definition, found := g_project_symbol_index.all_imported_structs[symbol]; found { location := definition.location; return location.file, location.line, location.column, true }
    if definition, found := g_project_symbol_index.all_imported_enums[symbol];   found { location := definition.location; return location.file, location.line, location.column, true }

    if qualified := find_qualified_symbol_in_procedure_source(enclosing_procedure_source, symbol); qualified != "" {
        import_alias, member_name, _ := split_qualified_name_at_dot(qualified)
        if imported_package := imported_package_by_import_alias(import_alias); imported_package != nil {
            if file, line, column, found := package_lookup_location(imported_package, member_name); found { return file, line, column, true }
        }
    }
    if imported_package := load_imported_package(path_parent_directory(current_file, context.temp_allocator)); imported_package != nil {
        if file, line, column, found := package_lookup_location(imported_package, symbol); found { return file, line, column, true }
    }
    return "", 0, 0, false
}

completions_for_import_alias :: proc(import_alias: string, prefix: string) -> string {
    imported_package := imported_package_by_import_alias(import_alias)
    if imported_package == nil { return "" }

    import_path  := g_project_symbol_index.import_aliases[import_alias]
    display_name := import_path if import_path != "" else import_alias

    lines := make([dynamic]string, context.temp_allocator)
    for name in imported_package.structs                { if strings.has_prefix(name, prefix) { append(&lines, strings.concatenate({name, "\t", display_name}))                          } }
    for name in imported_package.enums                  { if strings.has_prefix(name, prefix) { append(&lines, strings.concatenate({name, "\t", display_name}))                          } }
    for name, definition in imported_package.procs            { if strings.has_prefix(name, prefix) { append(&lines, strings.concatenate({name, "\t", proc_signature_summary(definition)}))           } }
    for name, definition in imported_package.unions           { if strings.has_prefix(name, prefix) { append(&lines, strings.concatenate({name, "\t", strings.join(definition.variants[:], " ")})) } }
    for name, type_name in imported_package.variables   { if strings.has_prefix(name, prefix) { append(&lines, strings.concatenate({name, "\t", type_name}))                             } }
    slice.sort(lines[:])
    return strings.join(lines[:], "\n")
}

Completion_Entry :: struct {
    name              : string,
    menu_origin_label : string,
    detail            : string,
    kind_rank         : int,
    priority          : int,
    declaration_order : int,
}

collect_local_scope_entries :: proc(entries: ^[dynamic]Completion_Entry, scope: Local_Scope, prefix: string) {
    parameter_count := len(scope.parameters)
    seen_names      := make(map[string]bool, context.temp_allocator)

    for parameter, index in scope.parameters {
        if !strings.has_prefix(parameter.name, prefix) { continue }
        seen_names[parameter.name] = true
        append(entries, Completion_Entry{name = parameter.name, menu_origin_label = scope.procedure_name, detail = parameter.type, kind_rank = 5, priority = 0, declaration_order = index})
    }

    BLOCK_TIER_SPAN :: 100000
    for block, block_index in scope.blocks {
        block_tier := parameter_count + block_index * BLOCK_TIER_SPAN

        for parameter, parameter_index in block.parameters {
            if !strings.has_prefix(parameter.name, prefix) || seen_names[parameter.name] { continue }
            seen_names[parameter.name] = true
            append(entries, Completion_Entry{name = parameter.name, menu_origin_label = scope.procedure_name, detail = parameter.type, kind_rank = 5, priority = 0, declaration_order = block_tier + parameter_index})
        }

        for name, definition in block.declarations.project_structs {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            seen_names[name] = true
            field_types := make([dynamic]string, context.temp_allocator)
            for field in definition.fields { append(&field_types, field.type) }
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = strings.join(field_types[:], " "), kind_rank = 1, priority = 0, declaration_order = block_tier + definition.location.line})
        }
        for name, definition in block.declarations.project_enums {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            seen_names[name] = true
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = strings.join(definition.values[:], " "), kind_rank = 2, priority = 0, declaration_order = block_tier + definition.location.line})
        }
        for name, definition in block.declarations.project_unions {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            seen_names[name] = true
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = strings.join(definition.variants[:], " "), kind_rank = 3, priority = 0, declaration_order = block_tier + definition.location.line})
        }
        for name, type_name in block.declarations.project_variables {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            seen_names[name] = true
            location := block.declarations.project_variable_locations[name]
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = type_name, kind_rank = 5, priority = 0, declaration_order = block_tier + location.line})
        }
        for name in block.declarations.deferred_types {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            seen_names[name] = true
            type_name, _ := local_scope_find_variable_type(scope, name)
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = type_name, kind_rank = 5, priority = 0, declaration_order = block_tier + block.declarations.project_variable_locations[name].line})
        }
        for name in block.declarations.map_lookup_expressions {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            seen_names[name] = true
            type_name, _ := local_scope_find_variable_type(scope, name)
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = type_name, kind_rank = 5, priority = 0, declaration_order = block_tier + block.declarations.project_variable_locations[name].line})
        }
        for name, value in block.declarations.project_constants {
            if !strings.has_prefix(name, prefix) || seen_names[name] { continue }
            loop_header_prefix := fmt.tprintf("%s for ", name)
            if !strings.has_prefix(value, loop_header_prefix) { continue }
            seen_names[name] = true
            append(entries, Completion_Entry{name = name, menu_origin_label = scope.procedure_name, detail = strings.trim_prefix(value, fmt.tprintf("%s ", name)), kind_rank = 6, priority = 0, declaration_order = block_tier})
        }
    }
}

completions_for_unqualified_prefix :: proc(prefix: string, current_file: string, local_scope: Maybe(Local_Scope) = nil) -> string {
    ambiguous_source_label :: proc(name: string, is_struct: bool) -> string {
        conflicts := g_project_symbol_index.imported_struct_conflicts[name] if is_struct else g_project_symbol_index.imported_enum_conflicts[name]
        builder := strings.builder_make(context.temp_allocator)
        strings.write_string(&builder, "ambiguous: ")
        for import_alias, alias_index in conflicts {
            if alias_index > 0 { strings.write_string(&builder, ", ") }
            import_path := g_project_symbol_index.import_aliases[import_alias]
            strings.write_string(&builder, import_path if import_path != "" else import_alias)
        }
        return strings.to_string(builder)
    }

    unambiguous_source_label :: proc(name: string, is_struct: bool) -> string {
        import_alias := g_project_symbol_index.imported_struct_origin_alias[name] if is_struct else g_project_symbol_index.imported_enum_origin_alias[name]
        import_path  := g_project_symbol_index.import_aliases[import_alias]
        return import_path if import_path != "" else import_alias
    }

    entries := make([dynamic]Completion_Entry, context.temp_allocator)

    if scope, has_scope := local_scope.?; has_scope {
        collect_local_scope_entries(&entries, scope, prefix)
    }

    collect :: proc(entries: ^[dynamic]Completion_Entry, current_file: string, name: string, source_file: string, detail: string, kind_rank: int) {
        priority := 1 if source_file == current_file else 2
        append(entries, Completion_Entry{name = name, menu_origin_label = path_basename(source_file), detail = detail, kind_rank = kind_rank, priority = priority})
    }

    for name, definition in g_project_symbol_index.project_structs {
        if !strings.has_prefix(name, prefix) { continue }
        field_types := make([dynamic]string, context.temp_allocator)
        for field in definition.fields { append(&field_types, field.type) }
        collect(&entries, current_file, name, definition.location.file, strings.join(field_types[:], " "), 1)
    }
    for name, definition in g_project_symbol_index.project_enums {
        if !strings.has_prefix(name, prefix) { continue }
        collect(&entries, current_file, name, definition.location.file, strings.join(definition.values[:], " "), 2)
    }
    for name, definition in g_project_symbol_index.project_unions {
        if !strings.has_prefix(name, prefix) { continue }
        collect(&entries, current_file, name, definition.location.file, strings.join(definition.variants[:], " "), 3)
    }
    for name, definition in g_project_symbol_index.project_procs {
        if !strings.has_prefix(name, prefix) { continue }
        collect(&entries, current_file, name, definition.location.file, proc_signature_summary(definition), 4)
    }
    for name, type_name in g_project_symbol_index.project_variables {
        if !strings.has_prefix(name, prefix) { continue }
        collect(&entries, current_file, name, g_project_symbol_index.project_variable_locations[name].file, type_name, 5)
    }
    for name in g_project_symbol_index.all_imported_structs {
        if !strings.has_prefix(name, prefix) || name in g_project_symbol_index.project_structs { continue }
        definition   := g_project_symbol_index.all_imported_structs[name]
        field_types := make([dynamic]string, context.temp_allocator)
        for field in definition.fields { append(&field_types, field.type) }
        menu_origin_label := ambiguous_source_label(name, true) if name in g_project_symbol_index.imported_struct_conflicts else unambiguous_source_label(name, true)
        append(&entries, Completion_Entry{name = name, menu_origin_label = menu_origin_label, detail = strings.join(field_types[:], " "), kind_rank = 1, priority = 2})
    }
    for name in g_project_symbol_index.all_imported_enums {
        if !strings.has_prefix(name, prefix) || name in g_project_symbol_index.project_enums { continue }
        definition   := g_project_symbol_index.all_imported_enums[name]
        menu_origin_label := ambiguous_source_label(name, false) if name in g_project_symbol_index.imported_enum_conflicts else unambiguous_source_label(name, false)
        append(&entries, Completion_Entry{name = name, menu_origin_label = menu_origin_label, detail = strings.join(definition.values[:], " "), kind_rank = 2, priority = 2})
    }

    slice.sort_by(entries[:], proc(a, b: Completion_Entry) -> bool {
        if a.priority          != b.priority          { return a.priority < b.priority }
        if a.priority == 0 && a.declaration_order != b.declaration_order { return a.declaration_order < b.declaration_order }
        if a.menu_origin_label != b.menu_origin_label { return a.menu_origin_label < b.menu_origin_label }
        if a.kind_rank         != b.kind_rank         { return a.kind_rank < b.kind_rank }
        return a.name < b.name
    })

    builder := strings.builder_make(context.temp_allocator)
    for entry in entries {
        strings.write_string(&builder, entry.name)
        strings.write_byte(&builder, '\t')
        if entry.menu_origin_label != "" { strings.write_string(&builder, entry.menu_origin_label); strings.write_string(&builder, " │ ") }
        strings.write_string(&builder, entry.detail)
        strings.write_byte(&builder, '\n')
    }
    return strings.trim_right(strings.to_string(builder), "\n")
}

find_type_definition :: proc(type_name: string, local_scope: Maybe(Local_Scope) = nil) -> Type_Definition {
    lookup := strings.trim_prefix(type_name, "^")
    if scope, has_scope := local_scope.?; has_scope {
        if definition, _, found := local_scope_find_struct(scope, lookup); found { return definition }
        if definition, _, found := local_scope_find_enum(scope, lookup);   found { return definition }
    }
    if import_alias, member_name, has_dot := split_qualified_name_at_dot(lookup); has_dot {
        if imported_package := imported_package_by_import_alias(import_alias); imported_package != nil {
            if definition, found := imported_package.structs[member_name]; found { return definition }
            if definition, found := imported_package.enums[member_name];   found { return definition }
            return nil
        }
    }
    if definition, found := g_project_symbol_index.project_structs[lookup];      found { return definition }
    if definition, found := g_project_symbol_index.project_enums[lookup];        found { return definition }
    if definition, found := g_project_symbol_index.all_imported_structs[lookup]; found { return definition }
    if definition, found := g_project_symbol_index.all_imported_enums[lookup];   found { return definition }
    return nil
}

find_struct_field :: proc(struct_definition: Struct_Definition, field_name: string, local_scope: Maybe(Local_Scope), remaining_hops := 4) -> (Struct_Field, bool) {
    for field in struct_definition.fields { if field.name == field_name { return field, true } }
    if remaining_hops == 0 { return {}, false }
    for field in struct_definition.fields {
        if !field.is_embedded { continue }
        if embedded_definition, is_struct := find_type_definition(field.type, local_scope).(Struct_Definition); is_struct {
            if embedded_field, found := find_struct_field(embedded_definition, field_name, local_scope, remaining_hops - 1); found { return embedded_field, true }
        }
    }
    return {}, false
}

write_struct_fields :: proc(builder: ^strings.Builder, definition: Struct_Definition, prefix: string, local_scope: Maybe(Local_Scope), remaining_hops := 4) {
    for field in definition.fields {
        if field.name == "_" || !strings.has_prefix(field.name, prefix) { continue }
        strings.write_string(builder, field.name); strings.write_byte(builder, '\t'); strings.write_string(builder, field.type); strings.write_byte(builder, '\n')
    }
    if remaining_hops == 0 { return }
    for field in definition.fields {
        if !field.is_embedded { continue }
        if embedded_definition, is_struct := find_type_definition(field.type, local_scope).(Struct_Definition); is_struct {
            write_struct_fields(builder, embedded_definition, prefix, local_scope, remaining_hops - 1)
        }
    }
}

completions_for_type_members :: proc(type_name: string, prefix: string, local_scope: Maybe(Local_Scope) = nil) -> string {
    builder := strings.builder_make()
    #partial switch definition in find_type_definition(type_name, local_scope) {
    case Struct_Definition: write_struct_fields(&builder, definition, prefix, local_scope)
    case Enum_Definition:
        for value in definition.values {
            if strings.has_prefix(value, prefix) { strings.write_string(&builder, value); strings.write_byte(&builder, '\t'); strings.write_string(&builder, type_name); strings.write_byte(&builder, '\n') }
        }
    }
    return strings.trim_right(strings.to_string(builder), "\n")
}

find_field_type_within_type_name :: proc(type_name: string, field_name: string, local_scope: Maybe(Local_Scope) = nil) -> (string, bool) {
    if struct_definition, is_struct := find_type_definition(type_name, local_scope).(Struct_Definition); is_struct {
        field, found := find_struct_field(struct_definition, field_name, local_scope)
        return field.type, found
    }
    return "", false
}

resolve_dot_chain_to_final_type :: proc(dot_chain: string, local_scope: Maybe(Local_Scope) = nil, remaining_hops := 8) -> string {
    chain_segments := split_dot_chain(dot_chain)
    if len(chain_segments) == 0 || chain_segments[0] == "" { return "" }

    current_type  := ""
    segment_start := 1

    if _, is_import_alias := imported_package_directory(chain_segments[0]); is_import_alias {
        if len(chain_segments) == 1 { return "" }
        import_alias               := chain_segments[0]
        member_name, member_suffix := split_chain_segment(chain_segments[1])
        if imported_package := imported_package_by_import_alias(import_alias); imported_package != nil {
            if _, ok := imported_package.structs[member_name]; ok && member_suffix == "" {
                current_type  = strings.concatenate({import_alias, ".", member_name}, context.temp_allocator)
                segment_start = 2
            } else if _, ok := imported_package.enums[member_name]; ok && member_suffix == "" {
                current_type  = strings.concatenate({import_alias, ".", member_name}, context.temp_allocator)
                segment_start = len(chain_segments)
            } else if definition, ok := imported_package.procs[member_name]; ok && strings.has_prefix(member_suffix, "(") && len(definition.returns) > 0 {
                current_type  = apply_chain_suffix(definition.returns[0], member_suffix[bracket_group_length(member_suffix):])
                segment_start = 2
            } else if variable_type, ok := imported_package.variables[member_name]; ok {
                current_type  = apply_chain_suffix(variable_type, member_suffix)
                segment_start = 2
            }
        }
        if current_type == "" { current_type = resolve_dot_chain_head_to_type_name(chain_segments[0], local_scope, remaining_hops); segment_start = 1 }
    } else {
        current_type = resolve_dot_chain_head_to_type_name(chain_segments[0], local_scope, remaining_hops)
    }

    if current_type == "" { return "" }

    for segment_index := segment_start; segment_index < len(chain_segments); segment_index += 1 {
        field_name, field_suffix := split_chain_segment(chain_segments[segment_index])
        if field_name == "" { return "" }
        next_type, found := find_field_type_within_type_name(current_type, field_name, local_scope)
        if !found { return "" }
        current_type = apply_chain_suffix(next_type, field_suffix)
        if current_type == "" { return "" }
    }

    return current_type
}

completions_for_dot_chain :: proc(prefix: string, dot_chain: string, current_file: string, enclosing_procedure_source: string = "", cursor_line_offset: int = -1) -> string {
    local_scope: Maybe(Local_Scope)
    if scope, ok := parse_local_scope_from_enclosing_procedure_source(enclosing_procedure_source, cursor_line_offset); ok { local_scope = scope }

    if dot_chain == "" { return completions_for_unqualified_prefix(prefix, current_file, local_scope) }

    if _, is_import_alias := imported_package_directory(dot_chain); is_import_alias && strings.index_byte(dot_chain, '.') == -1 {
        return completions_for_import_alias(dot_chain, prefix)
    }

    current_type := resolve_dot_chain_to_final_type(dot_chain, local_scope)
    if current_type == "" { return "" }

    return completions_for_type_members(current_type, prefix, local_scope)
}

Local_Scope_Block :: struct {
    declarations      : Parsed_File_Declarations,
    line_offset       : int,
    parameters        : [dynamic]Named_Parameter,
}

Local_Scope :: struct {
    procedure_name : string,
    parameters     : [dynamic]Named_Parameter,
    blocks         : [dynamic]Local_Scope_Block,
    procs          : map[string]Proc_Definition,
}

parse_named_proc_header :: proc(header_source: string, start_line: int = 1) -> (procedure_name: string, parameters: [dynamic]Named_Parameter, header_end: int, ok: bool) {
    header_lexer      := lexer_from_source(header_source)
    header_lexer.line  = start_line
    for {
        token := lexer_consume_token(&header_lexer)
        if token.kind == .EOF { return "", nil, 0, false }
        if token.kind == .Identifier { procedure_name = token.text }
        if token.kind == .Double_Colon { break }
    }
    for lexer_peek_token(&header_lexer).kind == .Hash {
        lexer_consume_token(&header_lexer)
        if lexer_peek_token(&header_lexer).kind == .Identifier { lexer_consume_token(&header_lexer) }
    }
    if lexer_peek_token(&header_lexer).kind != .Identifier || lexer_peek_token(&header_lexer).text != "proc" { return "", nil, 0, false }
    lexer_consume_token(&header_lexer)

    if lexer_peek_token(&header_lexer).kind == .String_Literal { lexer_consume_token(&header_lexer) }
    open_parenthesis := lexer_consume_token(&header_lexer)
    if open_parenthesis.kind != .Other || open_parenthesis.text != "(" { return "", nil, 0, false }
    parameters = parse_named_parameter_list(&header_lexer)
    if lexer_peek_token(&header_lexer).kind == .Other && lexer_peek_token(&header_lexer).text == ")" { lexer_consume_token(&header_lexer) }
    header_end = header_lexer.pos

    if lexer_peek_token(&header_lexer).kind == .Other && lexer_peek_token(&header_lexer).text == "-" {
        lexer_consume_token(&header_lexer)
        if lexer_peek_token(&header_lexer).kind == .Other && lexer_peek_token(&header_lexer).text == ">" { lexer_consume_token(&header_lexer) }
        if lexer_peek_token(&header_lexer).kind == .Other && lexer_peek_token(&header_lexer).text == "(" {
            lexer_consume_token(&header_lexer)
            for named_return in parse_named_parameter_list(&header_lexer) { append(&parameters, named_return) }
            if lexer_peek_token(&header_lexer).kind == .Other && lexer_peek_token(&header_lexer).text == ")" { lexer_consume_token(&header_lexer); header_end = header_lexer.pos }
        } else {
            arrow_line := lexer_peek_token(&header_lexer).line
            for {
                peeked := lexer_peek_token(&header_lexer)
                if peeked.kind == .EOF || peeked.kind == .Open_Brace || peeked.line > arrow_line { break }
                if peeked.kind == .Hash || (peeked.kind == .Other && peeked.text == "-") { break }
                lexer_consume_token(&header_lexer)
                header_end = header_lexer.pos
            }
        }
    }
    return procedure_name, parameters, header_end, true
}

parse_local_scope_from_enclosing_procedure_source :: proc(enclosing_procedure_source: string, cursor_line_offset: int) -> (scope: Local_Scope, ok: bool) {
    procedure_name, parameters, header_end, header_ok := parse_named_proc_header(enclosing_procedure_source)
    if !header_ok { return {}, false }
    scope.procedure_name = procedure_name
    scope.parameters     = parameters

    body_start := -1
    remaining_lexer := lexer_from_source(enclosing_procedure_source[header_end:])
    for {
        peeked := lexer_peek_token(&remaining_lexer)
        if peeked.kind == .EOF { return {}, false }
        if peeked.kind == .Open_Brace { lexer_consume_token(&remaining_lexer); body_start = header_end + remaining_lexer.pos; break }
        lexer_consume_token(&remaining_lexer)
    }

    proc_end_line, _ := find_matching_close_brace_line(enclosing_procedure_source[body_start:], start_line = 1)
    if proc_end_line == -1 { return {}, false }
    if cursor_line_offset < 0 || cursor_line_offset >= proc_end_line { return {}, false }

    cursor_line          := cursor_line_offset + 1
    enclosing_blocks     := find_innermost_enclosing_blocks(enclosing_procedure_source[body_start:], block_start_line = 1, cursor_line = cursor_line)
    scope.blocks          = make([dynamic]Local_Scope_Block, len(enclosing_blocks), context.temp_allocator)
    accumulated_procs    := make(map[string]Proc_Definition, context.temp_allocator)
    for block_index := len(enclosing_blocks)-1; block_index >= 0; block_index -= 1 {
        block       := enclosing_blocks[block_index]
        declarations := parse_file_declarations("", block.source, accumulated_procs)
        for name, definition in declarations.project_procs {
            if name in accumulated_procs { continue }
            absolute_definition := definition
            absolute_definition.location.line += block.line - 1
            accumulated_procs[name] = absolute_definition
        }
        scope.blocks[block_index] = Local_Scope_Block{declarations = declarations, line_offset = block.line - 1, parameters = block.parameters}
    }
    scope.procs = accumulated_procs
    return scope, true
}

find_matching_close_brace_line :: proc(body_source: string, start_line: int) -> (close_line: int, close_offset: int) {
    lexer     := lexer_from_source(body_source)
    lexer.line = start_line
    terminated: bool
    close_line, terminated = lexer_skip_balanced_block(&lexer)
    if !terminated { return -1, -1 }
    return close_line, lexer.pos
}

Source_Block :: struct {
    source     : string,
    line       : int,
    parameters : [dynamic]Named_Parameter,
}

find_innermost_enclosing_blocks :: proc(block_source: string, block_start_line: int, cursor_line: int) -> [dynamic]Source_Block {
    blocks := make([dynamic]Source_Block, context.temp_allocator)
    append(&blocks, Source_Block{source = block_source, line = block_start_line})

    current_source := block_source
    current_line   := block_start_line
    for {
        lexer                  := lexer_from_source(current_source)
        lexer.line              = current_line
        found_child            := false
        statement_start_offset := 0
        child_source: string
        child_line:       int
        child_parameters: [dynamic]Named_Parameter

        for {
            token := lexer_consume_token(&lexer)
            if token.kind == .EOF { break }
            if token.kind == .Open_Brace {
                open_line   := token.line
                open_offset := lexer.pos
                close_line, terminated := lexer_skip_balanced_block(&lexer)
                if !terminated { break }
                if cursor_line >= open_line && cursor_line <= close_line {
                    child_source = current_source[open_offset : lexer.pos - 1]
                    child_line   = open_line
                    header_input       := current_source[statement_start_offset:open_offset]
                    header_start_line  := open_line - strings.count(header_input, "\n")
                    if _, header_parameters, header_end, header_ok := parse_named_proc_header(header_input, header_start_line); header_ok {
                        text_between_header_and_body := current_source[statement_start_offset + header_end : open_offset - 1]
                        if strings.trim_space(text_between_header_and_body) == "" { child_parameters = header_parameters }
                    }
                    found_child  = true
                    break
                }
                statement_start_offset = lexer.pos
            }
        }

        if !found_child { break }
        append(&blocks, Source_Block{source = child_source, line = child_line, parameters = child_parameters})
        current_source = child_source
        current_line   = child_line
    }

    slice.reverse(blocks[:])
    return blocks
}

MAX_FRAME_BYTES :: 4 * 1024 * 1024

read_exactly_n_bytes :: proc(file_descriptor: posix.FD, buffer: []u8) -> bool {
    total := 0
    for total < len(buffer) {
        bytes_read := posix.read(file_descriptor, &buffer[total], uint(len(buffer))-uint(total))
        if bytes_read <= 0 { return false }
        total += bytes_read
    }
    return true
}

write_all_bytes :: proc(file_descriptor: posix.FD, buffer: []u8) -> bool {
    total := 0
    for total < len(buffer) {
        bytes_written := posix.write(file_descriptor, &buffer[total], uint(len(buffer))-uint(total))
        if bytes_written <= 0 { return false }
        total += bytes_written
    }
    return true
}

INLINE_FRAME_CAPACITY :: 4096

write_uint32_as_hex8 :: proc(buffer: []u8, value: int) {
    digits := "0123456789abcdef"
    remaining_value := u32(value)
    for digit_index := 7; digit_index >= 0; digit_index -= 1 { buffer[digit_index] = digits[remaining_value & 0xf]; remaining_value >>= 4 }
}

write_length_prefixed_frame :: proc(file_descriptor: posix.FD, message: string) -> bool {
    body       := transmute([]u8)message
    byte_count := len(body)
    if byte_count+8 <= INLINE_FRAME_CAPACITY {
        buffer: [INLINE_FRAME_CAPACITY]u8
        write_uint32_as_hex8(buffer[:8], byte_count)
        copy(buffer[8:], body)
        return write_all_bytes(file_descriptor, buffer[:8+byte_count])
    }
    length_header: [8]u8
    write_uint32_as_hex8(length_header[:], byte_count)
    return write_all_bytes(file_descriptor, length_header[:]) && write_all_bytes(file_descriptor, body)
}

read_length_prefixed_frame :: proc(file_descriptor: posix.FD, allocator := context.allocator) -> (string, bool) {
    length_header: [8]u8
    if !read_exactly_n_bytes(file_descriptor, length_header[:]) { return "", false }
    frame_length, parse_ok := strconv.parse_int(string(length_header[:]), 16)
    if !parse_ok                   { return "", false }
    if frame_length > MAX_FRAME_BYTES { return "", false }
    if frame_length == 0              { return "", true  }
    body := make([]u8, frame_length, allocator)
    if !read_exactly_n_bytes(file_descriptor, body) { delete(body, allocator); return "", false }
    return string(body), true
}

unix_socket_path_for_project_root :: proc(project_root: string, allocator := context.allocator) -> string {
    path_hash := xxhash.XXH64(transmute([]u8)project_root, 0)
    return fmt.aprintf("/tmp/gjallarhorn_%016x_%d.sock", path_hash, posix.getpid(), allocator = allocator)
}

unix_sockaddr_from_path :: proc(socket_path: string) -> posix.sockaddr_un {
    socket_address: posix.sockaddr_un
    socket_address.sun_family = .UNIX
    when ODIN_OS == .Darwin { socket_address.sun_len = u8(size_of(socket_address)) }
    copy(socket_address.sun_path[:], socket_path)
    return socket_address
}

signal_handler :: proc "c" (signal_number: posix.Signal) {
    if g_socket_path_c != nil { posix.unlink(g_socket_path_c) }
    posix.exit(0)
}

install_signal_handlers :: proc() {
    ignore_action: posix.sigaction_t
    ignore_action.sa_handler = transmute(proc "c" (posix.Signal))posix.SIG_IGN
    posix.sigaction(.SIGPIPE, &ignore_action, nil)

    terminate_action: posix.sigaction_t
    terminate_action.sa_handler = signal_handler
    posix.sigaction(.SIGTERM, &terminate_action, nil)
    posix.sigaction(.SIGINT,  &terminate_action, nil)
}

run_daemon :: proc(initial_file: string) {
    install_signal_handlers()
    g_persistent_allocator = context.allocator

    source_directory   := path_parent_directory(initial_file);                   defer delete(source_directory)
    project_root := find_project_root(source_directory);                   defer delete(project_root)
    socket_path  := unix_socket_path_for_project_root(project_root); defer delete(socket_path)
    g_project_root_prefix = strings.concatenate({strings.trim_right(project_root, "/"), "/"})

    socket_path_c   := strings.clone_to_cstring(socket_path)
    g_socket_path_c  = socket_path_c
    posix.unlink(socket_path_c)

    build_symbol_index(project_root)

    server_file_descriptor := posix.socket(.UNIX, .STREAM)
    if int(server_file_descriptor) < 0 { fmt.eprintfln("socket() failed: %v", posix.errno()); os.exit(1) }

    socket_address := unix_sockaddr_from_path(socket_path)
    if posix.bind(server_file_descriptor, cast(^posix.sockaddr)&socket_address, posix.socklen_t(size_of(socket_address))) == .FAIL {
        fmt.eprintfln("bind() failed: %v", posix.errno()); os.exit(1)
    }
    if posix.listen(server_file_descriptor, 8) == .FAIL {
        fmt.eprintfln("listen() failed: %v", posix.errno()); os.exit(1)
    }

    fmt.eprintfln("socket:%s", socket_path)

    when DEV {
        log_path := fmt.aprintf("/tmp/gjallarhorn_%016x.log", xxhash.XXH64(transmute([]u8)project_root, 0))
        defer delete(log_path)
        log_file, log_error := os.open(log_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC)
        if log_error == nil { os.stderr = log_file }
    }

    accept_client_connections(server_file_descriptor)
    posix.close(server_file_descriptor)
    posix.unlink(socket_path_c)
}

accept_client_connections :: proc(server_file_descriptor: posix.FD) {
    descriptors := make([dynamic]posix.pollfd)
    defer delete(descriptors)
    append(&descriptors, posix.pollfd{fd = server_file_descriptor, events = {.IN}})

    for {
        timeout_milliseconds := i32(IDLE_SHUTDOWN_MILLISECONDS) if len(descriptors) == 1 else -1
        ready := posix.poll(raw_data(descriptors), posix.nfds_t(len(descriptors)), timeout_milliseconds)
        if ready == 0 { return }
        if ready < 0 {
            if posix.errno() == .EINTR { continue }
            fmt.eprintfln("poll() failed: %v", posix.errno())
            return
        }

        for index := len(descriptors) - 1; index >= 1; index -= 1 {
            if descriptors[index].revents == {} || serve_client_request(descriptors[index].fd) { continue }
            posix.close(descriptors[index].fd)
            unordered_remove(&descriptors, index)
        }

        if .IN in descriptors[0].revents {
            client_file_descriptor := posix.accept(server_file_descriptor, nil, nil)
            if int(client_file_descriptor) < 0 { continue }
            read_timeout := posix.timeval{tv_sec = CLIENT_READ_TIMEOUT_SECONDS}
            posix.setsockopt(client_file_descriptor, posix.SOL_SOCKET, .RCVTIMEO, &read_timeout, size_of(read_timeout))
            append(&descriptors, posix.pollfd{fd = client_file_descriptor, events = {.IN}})
        }
    }
}

read_request_frames :: proc(client_file_descriptor: posix.FD, frames: []string) -> bool {
    for &frame in frames {
        received, received_ok := read_length_prefixed_frame(client_file_descriptor, context.temp_allocator)
        if !received_ok { return false }
        frame = received
    }
    return true
}

serve_client_request :: proc(client_file_descriptor: posix.FD) -> bool {
    free_all(context.temp_allocator)
    context.allocator = context.temp_allocator
    g_request_file    = nil

    command, command_ok := read_length_prefixed_frame(client_file_descriptor, context.temp_allocator)
    if !command_ok { return false }

    switch command {
    case "complete":
        frames: [4]string
        if !read_request_frames(client_file_descriptor, frames[:]) { return false }
        g_request_file  = g_indexed_files[frames[0]]
        cursor_line, _ := strconv.parse_int(frames[3])
        procedure_source, cursor_line_offset, _ := extract_enclosing_procedure(g_request_file, cursor_line)
        when DEV { timer_start := time.now() }
        result := completions_for_dot_chain(frames[1], frames[2], frames[0], procedure_source, cursor_line_offset)
        when DEV { fmt.eprintfln("complete: elapsed=%v bytes=%d", time.since(timer_start), len(result)) }
        return write_length_prefixed_frame(client_file_descriptor, result)

    case "hover":
        frames: [4]string
        if !read_request_frames(client_file_descriptor, frames[:]) { return false }
        g_request_file  = g_indexed_files[frames[0]]
        cursor_line, _ := strconv.parse_int(frames[3])
        procedure_source, cursor_line_offset, _ := extract_enclosing_procedure(g_request_file, cursor_line)
        return write_length_prefixed_frame(client_file_descriptor, hover_text_for_symbol(frames[1], frames[2], procedure_source, cursor_line_offset))

    case "goto":
        frames: [4]string
        if !read_request_frames(client_file_descriptor, frames[:]) { return false }
        g_request_file  = g_indexed_files[frames[0]]
        cursor_line, _ := strconv.parse_int(frames[3])
        procedure_source, cursor_line_offset, procedure_start_line := extract_enclosing_procedure(g_request_file, cursor_line)
        file, line, column, found := find_symbol_definition_location(frames[1], frames[2], procedure_source, frames[0], cursor_line_offset, procedure_start_line)
        return write_length_prefixed_frame(client_file_descriptor, fmt.tprintf("%s\t%d\t%d", file, line, column) if found else "")

    case "index":
        frames: [2]string
        if !read_request_frames(client_file_descriptor, frames[:]) { return false }
        context.allocator = g_persistent_allocator
        if index_file_source(frames[0], frames[1], true) { rebuild_import_index() }
        return true

    case "indexes_directory":
        frames: [1]string
        if !read_request_frames(client_file_descriptor, frames[:]) { return false }
        return write_length_prefixed_frame(client_file_descriptor, "1" if directory_is_indexed(path_parent_directory(frames[0], context.temp_allocator)) else "")
    }

    when DEV { fmt.eprintfln("unknown command: %q", command) }
    return false
}

main :: proc() {
    daemon_mode  := false
    initial_file := ""

    for argument_index := 1; argument_index < len(os.args); argument_index += 1 {
        argument := os.args[argument_index]
        if argument == "--daemon" {
            daemon_mode = true
            if argument_index+1 < len(os.args) {
                initial_file = os.args[argument_index+1]
                argument_index += 1
            }
        } else if argument == "--indent" {
            if argument_index+1 < len(os.args) {
                g_indent_spaces = os.args[argument_index+1]
                argument_index += 1
            }
        } else {
            g_project_root_markers = os.args[argument_index:]
            break
        }
    }

    if g_indent_spaces == "" { g_indent_spaces = "    " }

    if !daemon_mode || initial_file == "" {
        fmt.eprintfln("usage: gjallarhorn --daemon <absolute_filepath> --indent <spaces> [root_marker ...]")
        os.exit(1)
    }

    run_daemon(initial_file)
}
