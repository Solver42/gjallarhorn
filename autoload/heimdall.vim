vim9script

var g_daemon_handle_by_project_root: dict<dict<any>> = {}
var hover_popup_id: number = -1

def FindProjectRoot(dir: string): string
    var current_dir = dir
    while true
        for marker in g:gjallarhorn_root_markers
            if filereadable(current_dir .. '/' .. marker) || isdirectory(current_dir .. '/' .. marker)
                return current_dir
            endif
        endfor
        var parent_dir = fnamemodify(current_dir, ':h')
        if parent_dir ==# current_dir
            return dir
        endif
        current_dir = parent_dir
    endwhile
    return dir
enddef

def EncodeLengthPrefixedFrame(message: string): string
    return printf('%08x', len(message)) .. message
enddef

def ReadExactlyNBytes(handle: dict<any>, byte_count: number): string
    while len(handle.read_buffer) < byte_count
        var chunk = ch_read(handle.channel, {timeout: g:gjallarhorn_request_timeout})
        if type(chunk) != v:t_string || chunk ==# ''
            ch_close(handle.channel)
            handle.read_buffer = ''
            return ''
        endif
        handle.read_buffer ..= chunk
    endwhile
    var result = strpart(handle.read_buffer, 0, byte_count)
    handle.read_buffer = strpart(handle.read_buffer, byte_count)
    return result
enddef

def ReadLengthPrefixedFrame(handle: dict<any>): string
    var length_header = ReadExactlyNBytes(handle, 8)
    if length_header ==# ''
        return ''
    endif
    var frame_length = str2nr(length_header, 16)
    return frame_length == 0 ? '' : ReadExactlyNBytes(handle, frame_length)
enddef

def OpenChannel(handle: dict<any>)
    try
        handle.channel = ch_open('unix:' .. handle.socket_path, {mode: 'raw', timeout: g:gjallarhorn_request_timeout})
        handle.read_buffer = ''
    catch
        remove(handle, 'channel')
    endtry
enddef

def OnDaemonStderrLine(handle: dict<any>, message: string)
    if message =~# '^socket:'
        handle.socket_path = substitute(matchstr(message, '^socket:\zs.*'), '[\r\n\t ]\+$', '', '')
        OpenChannel(handle)
    endif
enddef

def WarnIfDaemonChannelNotOpen(handle: dict<any>)
    if !has_key(handle, 'channel') && job_status(handle.job) ==# 'run'
        echom 'gjallarhorn: daemon channel did not open'
    endif
enddef

def ChannelIsOpen(handle: dict<any>): bool
    if job_status(handle.job) !=# 'run' || handle.socket_path ==# ''
        return false
    endif
    if !has_key(handle, 'channel') || ch_status(handle.channel) !=# 'open'
        OpenChannel(handle)
    endif
    return has_key(handle, 'channel') && ch_status(handle.channel) ==# 'open'
enddef

def SendFrames(handle: dict<any>, frames: list<string>): bool
    if empty(handle) || !ChannelIsOpen(handle)
        return false
    endif
    ch_sendraw(handle.channel, frames->mapnew((_, frame) => EncodeLengthPrefixedFrame(frame))->join(''))
    return true
enddef

def SendRequest(handle: dict<any>, frames: list<string>): string
    return SendFrames(handle, frames) ? ReadLengthPrefixedFrame(handle) : ''
enddef

export def EnsureDaemon(file_path: string)
    if !executable(g:gjallarhorn_bin)
        echom 'gjallarhorn: binary not found at ' .. g:gjallarhorn_bin
        return
    endif

    var project_root = FindProjectRoot(fnamemodify(file_path, ':h'))
    if g_daemon_handle_by_project_root->has_key(project_root)
        if job_status(g_daemon_handle_by_project_root[project_root].job) ==# 'run'
            return
        endif
        remove(g_daemon_handle_by_project_root, project_root)
    endif

    for existing_handle in g_daemon_handle_by_project_root->values()
        if SendRequest(existing_handle, ['indexes_directory', file_path]) !=# ''
            g_daemon_handle_by_project_root[project_root] = existing_handle
            return
        endif
    endfor

    var handle: dict<any> = {socket_path: '', read_buffer: '', synced_tick_by_file: {}}
    handle.job = job_start(
        [g:gjallarhorn_bin, '--daemon', file_path] + g:gjallarhorn_root_markers,
        {err_cb: (_, message) => OnDaemonStderrLine(handle, message), stoponexit: 'term'})
    if job_status(handle.job) ==# 'fail'
        echom 'gjallarhorn: failed to start daemon'
        return
    endif
    g_daemon_handle_by_project_root[project_root] = handle
    timer_start(g:gjallarhorn_startup_timeout, (_) => WarnIfDaemonChannelNotOpen(handle))
enddef

def HandleForFile(file_path: string): dict<any>
    return get(g_daemon_handle_by_project_root, FindProjectRoot(fnamemodify(file_path, ':h')), {})
enddef

def SynchronizeBuffer(handle: dict<any>, file_path: string)
    if get(handle.synced_tick_by_file, file_path, -1) == b:changedtick
        return
    endif
    if SendFrames(handle, ['index', file_path, getline(1, '$')->join("\n")])
        handle.synced_tick_by_file[file_path] = b:changedtick
    endif
enddef

def Query(command: string, word: string, dot_chain: string): string
    var file_path = expand('%:p')
    var handle    = HandleForFile(file_path)
    if empty(handle)
        return ''
    endif
    if job_status(handle.job) !=# 'run'
        EnsureDaemon(file_path)
        return ''
    endif
    SynchronizeBuffer(handle, file_path)
    return SendRequest(handle, [command, file_path, word, dot_chain, string(line('.'))])
enddef

def SkipBackwardOverBracketGroup(line_text: string, end_index: number): number
    if end_index <= 0
        return end_index
    endif
    var close_character = line_text[end_index - 1]
    if close_character !=# ')' && close_character !=# ']'
        return end_index
    endif
    var open_character = close_character ==# ')' ? '(' : '['
    var depth  = 1
    var cursor = end_index - 1
    while cursor > 0
        cursor -= 1
        if line_text[cursor] ==# close_character
            depth += 1
        elseif line_text[cursor] ==# open_character
            depth -= 1
            if depth == 0
                return cursor
            endif
        endif
    endwhile
    return end_index
enddef

def SkipBackwardOverChainSegment(line_text: string, end_index: number): number
    var cursor = SkipBackwardOverBracketGroup(line_text, end_index)
    while cursor > 0 && line_text[cursor - 1] =~# '\w'
        cursor -= 1
    endwhile
    return cursor
enddef

def ExtractDotChainBeforeIndex(line_text: string, start_index: number): string
    if start_index <= 0 || line_text[start_index - 1] !=# '.'
        return ''
    endif
    var last_dot_index = start_index - 1
    var column_index   = SkipBackwardOverChainSegment(line_text, last_dot_index)
    if column_index == last_dot_index
        return ''
    endif
    while column_index > 0 && line_text[column_index - 1] ==# '.'
        var next_dot_index = column_index - 1
        var segment_start  = SkipBackwardOverChainSegment(line_text, next_dot_index)
        if segment_start == next_dot_index
            break
        endif
        column_index = segment_start
    endwhile
    return line_text[column_index : last_dot_index - 1]
enddef

def StartOfCurrentWordColumn(): number
    var column_index = col('.') - 1
    var line_text    = getline('.')
    while column_index > 0 && line_text[column_index - 1] =~# '\w'
        column_index -= 1
    endwhile
    return column_index
enddef

def DotChainBeforeCursorWord(): string
    return ExtractDotChainBeforeIndex(getline('.'), StartOfCurrentWordColumn())
enddef

export def IndexBuffer()
    var file_path = expand('%:p')
    var handle    = HandleForFile(file_path)
    if file_path !=# '' && !empty(handle)
        SynchronizeBuffer(handle, file_path)
    endif
enddef

export def Completion(findstart: number, base: string): any
    if findstart
        return StartOfCurrentWordColumn()
    endif
    return Query('complete', base, DotChainBeforeCursorWord())->split("\n")->mapnew((_, entry) => {
        var parts = entry->split("\t")
        return {word: parts[0], menu: get(parts, 1, '')}
    })
enddef

export def ToggleHover()
    if hover_popup_id != -1 && !popup_getpos(hover_popup_id)->empty()
        popup_close(hover_popup_id)
        hover_popup_id = -1
        return
    endif
    var symbol = expand('<cword>')
    if symbol->empty() || (substitute(strpart(getline('.'), 0, col('.') - 1), '[^"]', '', 'g')->len() % 2) == 1
        return
    endif
    var response = Query('hover', symbol, DotChainBeforeCursorWord())
    if response =~# '^\s*$'
        return
    endif
    hover_popup_id = popup_atcursor(trim(response)->split('\n'), {
        border:      [1, 1, 1, 1],
        borderchars: ['─', '│', '─', '│', '┌', '┐', '┘', '└'],
        close:       'click',
        moved:       'any',
    })
enddef

export def GotoDefinition()
    var symbol = expand('<cword>')
    if symbol->empty()
        return
    endif
    var parts = Query('goto', symbol, DotChainBeforeCursorWord())->split("\t")
    if len(parts) < 3
        silent! normal! gd
        return
    endif
    normal! m'
    if resolve(parts[0]) !=# resolve(expand('%:p'))
        execute 'hide edit' fnameescape(parts[0])
    endif
    cursor(str2nr(parts[1]), str2nr(parts[2]))
enddef

export def SetupOdinBuffer()
    EnsureDaemon(expand('<afile>:p'))
    setlocal omnifunc=heimdall#Completion
    nnoremap <buffer> <silent> K  <cmd>call heimdall#ToggleHover()<CR>
    nnoremap <buffer> <silent> gd <cmd>call heimdall#GotoDefinition()<CR>
enddef
