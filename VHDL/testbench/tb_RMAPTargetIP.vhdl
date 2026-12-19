-------------------------------------------------------------------------------
-- RMAP protocol compliance testbench for RMAPTargetIP
-- against ECSS-E-ST-50-52C (5 February 2010).
--
-- The complete RMAPTargetIP (decoder + DMA controller + buffers + CRC) is
-- simulated; the SpaceWire CODEC is replaced by tb_SpaceWireCODECIP_model,
-- which exposes the CODEC FIFO interface. RMAP command packets are built
-- byte by byte, the expected reply is predicted independently from the
-- standard and compared character by character (including Reply SpaceWire
-- Address, CRCs and EOP/EEP), and the target memory is compared with a
-- shadow copy after every test.
--
-- Models in this testbench:
--   * bus slave : 64 KiB byte memory (address bits 15..0), big-endian byte
--                 lanes, random 0-3 wait states; addresses 0xDEADxxxx answer
--                 with busMasterTimeOutErrorIn instead of an acknowledge.
--   * user application (authorisation): Key must be 0x5A (else reject with
--                 status 3 "invalid key"), Target Logical Address must be 0xFE
--                 (else status 12), addresses 0xBAD0xxxx are rejected with
--                 status 10 "not authorised".
--
-- Every test is reported as PASS, FAIL (behaviour differs from the standard;
-- the clause is given) or INFO (behaviour the standard leaves open). The run
-- ends with a summary. Run for gBusWidth = 8, 16 and 32.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;
use IEEE.MATH_REAL.all;
use std.textio.all;

use work.SpaceWireCODECIPPackage.all;
use work.RMAPTargetIPPackage.all;
use work.tb_RMAPCodecModelPackage.all;

entity tb_RMAPTargetIP is
    generic (gBusWidth : integer := 32;
             gTraceFromUs : integer := 0;     -- debug trace window (0 = off)
             gTraceToUs   : integer := 0);
end tb_RMAPTargetIP;

architecture sim of tb_RMAPTargetIP is

    constant cPeriod : time    := 20 ns;
    constant cKey    : integer := 16#5A#;
    constant cTLA    : integer := 16#FE#;
    constant cILA    : integer := 16#67#;
    constant cNB     : integer := gBusWidth / 8;   -- bytes per bus word

    -- command codes (instruction bits 5..2: write, verify, reply, increment)
    constant cReadSingle   : integer := 2#0010#;
    constant cReadInc      : integer := 2#0011#;
    constant cRMW          : integer := 2#0111#;
    constant cWrSingleNoVerifyNoReply : integer := 2#1000#;
    constant cWrIncNoVerifyNoReply    : integer := 2#1001#;
    constant cWrSingleNoVerifyReply   : integer := 2#1010#;
    constant cWrIncNoVerifyReply      : integer := 2#1011#;
    constant cWrIncVerifyNoReply      : integer := 2#1101#;
    constant cWrSingleVerifyReply     : integer := 2#1110#;
    constant cWrIncVerifyReply        : integer := 2#1111#;

    type memArray is array (0 to 65535) of std_logic_vector (7 downto 0);
    function initMemory return memArray is
        variable m : memArray;
    begin
        for i in m'range loop
            m (i) := std_logic_vector (to_unsigned ((i * 7 + 3 + i / 256) mod 256, 8));
        end loop;
        return m;
    end function;

    signal clock : std_logic := '0';
    signal reset : std_logic := '1';
    signal done  : boolean   := false;

    signal busMasterCycleOut       : std_logic;
    signal busMasterStrobeOut      : std_logic;
    signal busMasterAddressOut     : std_logic_vector (31 downto 0);
    signal busMasterByteEnableOut  : std_logic_vector (cNB - 1 downto 0);
    signal busMasterDataIn         : std_logic_vector (gBusWidth - 1 downto 0) := (others => '0');
    signal busMasterDataOut        : std_logic_vector (gBusWidth - 1 downto 0);
    signal busMasterWriteEnableOut : std_logic;
    signal busMasterReadEnableOut  : std_logic;
    signal busMasterAcknowledgeIn  : std_logic := '0';
    signal busMasterTimeOutErrorIn : std_logic := '0';

    signal commandStateOut       : commandStateMachine;
    signal replyStateOut         : replyStateMachine;
    signal rmapLogicalAddressOut : std_logic_vector (7 downto 0);
    signal rmapCommandOut        : std_logic_vector (3 downto 0);
    signal rmapKeyOut            : std_logic_vector (7 downto 0);
    signal rmapInstructionOut             : std_logic_vector (7 downto 0);
    signal rmapInitiatorLogicalAddressOut : std_logic_vector (7 downto 0);
    signal rmapTransactionIDOut           : std_logic_vector (15 downto 0);
    signal rmapExtendedAddressOut         : std_logic_vector (7 downto 0);
    signal rmapAddressOut        : std_logic_vector (31 downto 0);
    signal rmapDataLengthOut     : std_logic_vector (23 downto 0);
    signal requestAuthorization  : std_logic;
    signal authorizeIn           : std_logic := '0';
    signal rejectIn              : std_logic := '0';
    signal replyStatusIn         : std_logic_vector (7 downto 0) := (others => '0');
    signal rmapErrorCode         : std_logic_vector (7 downto 0);
    signal errorIndication       : std_logic;
    signal writeDataIndication   : std_logic;
    signal readDataIndication    : std_logic;
    signal rmwDataIndication     : std_logic;
    signal statisticalInformation : bit32X8Array;

    signal memory         : memArray := initMemory;
    signal authRequests   : natural  := 0;
    -- header information seen by the user application at the last request
    signal seenInstruction, seenILA, seenExt : std_logic_vector (7 downto 0) := (others => '0');
    signal seenTID        : std_logic_vector (15 downto 0) := (others => '0');

    -- received replies (log of 9-bit characters, value 256+x = control char)
    type intArray is array (natural range <>) of integer;
    signal replyLog       : intArray (0 to 262143) := (others => 0);
    signal replyStart     : intArray (0 to 1023)   := (others => 0);
    signal replyEnd       : intArray (0 to 1023)   := (others => 0);
    signal replyCount     : natural := 0;

begin

    clock <= not clock after cPeriod / 2 when not done else '0';

    dut : entity work.RMAPTargetIP
        generic map (gBusWidth => gBusWidth)
        port map (
            clock => clock, reset => reset,
            transmitClock => clock, receiveClock => clock,
            spaceWireDataIn => '0', spaceWireStrobeIn => '0',
            spaceWireDataOut => open, spaceWireStrobeOut => open,
            busMasterCycleOut => busMasterCycleOut,
            busMasterStrobeOut => busMasterStrobeOut,
            busMasterAddressOut => busMasterAddressOut,
            busMasterByteEnableOut => busMasterByteEnableOut,
            busMasterDataIn => busMasterDataIn,
            busMasterDataOut => busMasterDataOut,
            busMasterWriteEnableOut => busMasterWriteEnableOut,
            busMasterReadEnableOut => busMasterReadEnableOut,
            busMasterAcknowledgeIn => busMasterAcknowledgeIn,
            busMasterTimeOutErrorIn => busMasterTimeOutErrorIn,
            tickIn => '0', timeIn => (others => '0'), controlFlagsIn => (others => '0'),
            tickOut => open, timeOut => open, controlFlagsOut => open,
            linkStart => '1', linkDisable => '0', autoStart => '0',
            linkStatus => open, errorStatus => open,
            transmitClockDivideValue => (others => '0'),
            commandStateOut => commandStateOut, replyStateOut => replyStateOut,
            rmapLogicalAddressOut => rmapLogicalAddressOut,
            rmapCommandOut => rmapCommandOut, rmapKeyOut => rmapKeyOut,
            rmapInstructionOut => rmapInstructionOut,
            rmapInitiatorLogicalAddressOut => rmapInitiatorLogicalAddressOut,
            rmapTransactionIDOut => rmapTransactionIDOut,
            rmapExtendedAddressOut => rmapExtendedAddressOut,
            rmapAddressOut => rmapAddressOut, rmapDataLengthOut => rmapDataLengthOut,
            requestAuthorization => requestAuthorization,
            authorizeIn => authorizeIn, rejectIn => rejectIn, replyStatusIn => replyStatusIn,
            rmapErrorCode => rmapErrorCode, errorIndication => errorIndication,
            writeDataIndication => writeDataIndication, readDataIndication => readDataIndication,
            rmwDataIndication => rmwDataIndication,
            statisticalInformationClear => '0', statisticalInformation => statisticalInformation);

    trace : process (clock)
        variable last : line;
        variable cur  : line;
    begin
        if rising_edge (clock) and gTraceToUs > 0 and now >= gTraceFromUs * 1 us and now <= gTraceToUs * 1 us then
            write (cur, commandStateMachine'image (commandStateOut) & " " & replyStateMachine'image (replyStateOut) &
                   " stb=" & std_logic'image (busMasterStrobeOut) & " we=" & std_logic'image (busMasterWriteEnableOut) &
                   " a=" & integer'image (to_integer (unsigned (busMasterAddressOut (15 downto 0)))) &
                   " req=" & std_logic'image (requestAuthorization) & " tx=" & std_logic'image (modelTxWrite));
            if last = null or last.all /= cur.all then
                report cur.all;
                deallocate (last);
                last := cur;
                cur  := null;
            else
                deallocate (cur);
            end if;
        end if;
    end process;

    ----------------------------------------------------------------------
    -- Bus slave: memory with random wait states and a timeout region.
    ----------------------------------------------------------------------
    busSlave : process (clock)
        type slaveState is (idle, busy, waitLow);
        variable st     : slaveState := idle;
        variable cnt    : integer    := 0;
        variable s1, s2 : positive   := 777;
        variable r      : real;
        variable base   : integer;
        variable lane   : integer;
    begin
        if rising_edge (clock) then
            busMasterAcknowledgeIn  <= '0';
            busMasterTimeOutErrorIn <= '0';
            case st is
                when idle =>
                    if (busMasterStrobeOut = '1') then
                        uniform (s1, s2, r);
                        cnt := integer (trunc (r * 4.0));
                        st  := busy;
                    end if;
                when busy =>
                    if (cnt > 0) then
                        cnt := cnt - 1;
                    else
                        if (busMasterAddressOut (31 downto 16) = x"DEAD") then
                            busMasterTimeOutErrorIn <= '1';
                        else
                            base := to_integer (unsigned (busMasterAddressOut (15 downto 0)));
                            for k in 0 to cNB - 1 loop
                                lane := cNB - 1 - k;        -- big-endian
                                if (busMasterWriteEnableOut = '1') then
                                    if (busMasterByteEnableOut (lane) = '1') then
                                        memory ((base + k) mod 65536) <= busMasterDataOut (lane * 8 + 7 downto lane * 8);
                                    end if;
                                else
                                    busMasterDataIn (lane * 8 + 7 downto lane * 8) <= memory ((base + k) mod 65536);
                                end if;
                            end loop;
                            busMasterAcknowledgeIn <= '1';
                        end if;
                        st := waitLow;
                    end if;
                when waitLow =>
                    if (busMasterStrobeOut = '0') then
                        st := idle;
                    end if;
            end case;
        end if;
    end process;

    ----------------------------------------------------------------------
    -- User application: authorisation of decoded commands.
    ----------------------------------------------------------------------
    userApplication : process (clock)
        variable responded : boolean := false;
        variable delay     : integer := -1;        -- random user response latency
        variable s1, s2    : positive := 99;
        variable r         : real;
    begin
        if rising_edge (clock) then
            if (requestAuthorization = '1' and not responded and delay < 0) then
                uniform (s1, s2, r);
                delay := integer (trunc (r * 7.0));    -- 0 to 6 cycles
                authRequests <= authRequests + 1;
            end if;
            if (requestAuthorization = '1' and not responded and delay > 0) then
                delay := delay - 1;
            elsif (requestAuthorization = '1') then
                if (not responded) then
                    responded    := true;
                    seenInstruction <= rmapInstructionOut;
                    seenILA         <= rmapInitiatorLogicalAddressOut;
                    seenTID         <= rmapTransactionIDOut;
                    seenExt         <= rmapExtendedAddressOut;
                    if (to_integer (unsigned (rmapKeyOut)) /= cKey) then
                        rejectIn <= '1'; replyStatusIn <= x"03";
                    elsif (to_integer (unsigned (rmapLogicalAddressOut)) /= cTLA) then
                        rejectIn <= '1'; replyStatusIn <= x"0C";
                    elsif (rmapExtendedAddressOut /= x"00") then   -- only extended address 0 implemented
                        rejectIn <= '1'; replyStatusIn <= x"0A";
                    elsif (rmapAddressOut (31 downto 16) = x"BAD0") then
                        rejectIn <= '1'; replyStatusIn <= x"0A";
                    else
                        authorizeIn <= '1'; replyStatusIn <= x"00";
                    end if;
                end if;
            else
                responded   := false;
                delay       := -1;
                authorizeIn <= '0';
                rejectIn    <= '0';
            end if;
        end if;
    end process;

    ----------------------------------------------------------------------
    -- Reply collector.
    ----------------------------------------------------------------------
    collector : process (clock)
        variable pos   : natural := 0;
        variable first : boolean := true;
        variable n     : natural := 0;
    begin
        if rising_edge (clock) then
            if (modelTxWrite = '1') then
                if first then
                    replyStart (n) <= pos;
                    first := false;
                end if;
                replyLog (pos) <= to_integer (unsigned (modelTxData));
                pos := pos + 1;
                if (modelTxData (8) = '1') then
                    replyEnd (n) <= pos;
                    n          := n + 1;
                    replyCount <= n;
                    first      := true;
                end if;
            end if;
        end if;
    end process;

    ----------------------------------------------------------------------
    -- Test sequencer.
    ----------------------------------------------------------------------
    sequencer : process
        type byteBuf is array (0 to 8191) of integer;
        type raArray is array (0 to 11) of integer;
        variable pkt, expd, cdata, cmask, rdata : byteBuf;
        variable plen, elen, dataStart          : integer;
        variable shadow    : memArray := initMemory;
        variable nextReply : natural  := 0;
        variable nPass, nFail, nInfo : natural := 0;
        variable failList, infoList  : line;
        variable ra        : raArray  := (others => 0);
        variable noRA      : raArray  := (others => 0);
        variable s1, s2    : positive := 4242;
        variable r         : real;
        variable ok        : boolean;
        variable tid       : integer  := 16#1000#;
        variable a, n, st  : integer;
        variable gotReply  : boolean;
        variable L         : line;
        variable liveAddr  : integer  := 16#C000#;

        ------------------------------------------------------------------
        function crc (b : byteBuf; first, last : integer) return integer is
            variable c : unsigned (7 downto 0) := x"00";
        begin
            for i in first to last loop
                c := c xor to_unsigned (b (i), 8);
                for k in 0 to 7 loop
                    if c (0) = '1' then c := ('0' & c (7 downto 1)) xor x"E0";
                    else c := '0' & c (7 downto 1); end if;
                end loop;
            end loop;
            return to_integer (c);
        end function;

        function hex2 (v : integer) return string is
            constant h : string (1 to 16) := "0123456789ABCDEF";
            variable x : integer := v mod 256;
        begin
            if v >= 256 then
                if v = 256 then return "EOP"; elsif v = 257 then return "EEP"; end if;
            end if;
            return h (x / 16 + 1) & h (x mod 16 + 1);
        end function;

        -- implementation's alignment rule (user manual section 7.2)
        function alignmentOK (addr, len : integer) return boolean is
        begin
            if gBusWidth = 8 then return true; end if;
            if len = 0 then return true; end if;       -- no memory access
            if len = 1 then return true; end if;
            if gBusWidth = 16 then
                return (len mod 2 = 0) and (addr mod 2 = 0);
            end if;
            if len = 2 then return addr mod 2 = 0; end if;
            return (len mod 4 = 0) and (addr mod 4 = 0);
        end function;

        ------------------------------------------------------------------
        procedure result (name : string; pass : boolean; clause : string; detail : string := "") is
        begin
            if pass then
                nPass := nPass + 1;
                report "PASS  " & name;
            else
                nFail := nFail + 1;
                report "FAIL  " & name & "  [" & clause & "]  " & detail severity error;
                write (failList, "  - " & name & "  [" & clause & "]" & LF);
            end if;
        end procedure;

        procedure info (name : string; detail : string) is
        begin
            nInfo := nInfo + 1;
            report "INFO  " & name & "  " & detail;
            write (infoList, "  - " & name & ": " & detail & LF);
        end procedure;

        ------------------------------------------------------------------
        -- Build a command header into pkt (0 .. plen-1), including header CRC.
        procedure header (pt, cmd, ral, key, tla : integer; ra : raArray;
                          ila, xid, ext : integer; addr : unsigned (31 downto 0); dl : integer;
                          protocol : integer := 1) is
        begin
            pkt (0) := tla;
            pkt (1) := protocol;
            pkt (2) := pt * 64 + cmd * 4 + ral;
            pkt (3) := key;
            plen := 4;
            for i in 0 to 4 * ral - 1 loop
                pkt (plen) := ra (i); plen := plen + 1;
            end loop;
            pkt (plen) := ila;             plen := plen + 1;
            pkt (plen) := (xid / 256) mod 256; plen := plen + 1;
            pkt (plen) := xid mod 256;     plen := plen + 1;
            pkt (plen) := ext;             plen := plen + 1;
            for i in 3 downto 0 loop
                pkt (plen) := to_integer (addr (i * 8 + 7 downto i * 8)); plen := plen + 1;
            end loop;
            pkt (plen) := (dl / 65536) mod 256; plen := plen + 1;
            pkt (plen) := (dl / 256) mod 256;   plen := plen + 1;
            pkt (plen) := dl mod 256;           plen := plen + 1;
            pkt (plen) := crc (pkt, 0, plen - 1); plen := plen + 1;
            dataStart := plen;
        end procedure;

        -- Append n data bytes (pseudo-random, kept in cdata) to pkt.
        procedure appendData (count : integer) is
        begin
            for i in 0 to count - 1 loop
                uniform (s1, s2, r);
                cdata (i) := integer (trunc (r * 256.0)) mod 256;
                pkt (plen) := cdata (i); plen := plen + 1;
            end loop;
        end procedure;

        procedure appendDataCRC is
        begin
            pkt (plen) := crc (pkt, dataStart, plen - 1); plen := plen + 1;
        end procedure;

        -- Push pkt to the receive FIFO, terminated by EOP (term=0) or EEP (term=1).
        procedure send (term : integer := 0) is
        begin
            for i in 0 to plen - 1 loop
                modelRxData  <= '0' & std_logic_vector (to_unsigned (pkt (i), 8));
                modelRxWrite <= '1';
                wait until rising_edge (clock);
            end loop;
            modelRxData  <= '1' & std_logic_vector (to_unsigned (term, 8));
            modelRxWrite <= '1';
            wait until rising_edge (clock);
            modelRxWrite <= '0';
        end procedure;

        ------------------------------------------------------------------
        -- Expected reply per ECSS-E-ST-50-52C 5.3.2 / 5.4.2 / 5.5.2.
        procedure expectHeader (cmd, ral : integer; ra : raArray; status, xid : integer;
                                readType : boolean; dl : integer) is
            variable leading : boolean := true;
            variable h0      : integer;
        begin
            elen := 0;
            -- Reply SpaceWire Address (5.1.6 c, d, e)
            for i in 0 to 4 * ral - 1 loop
                if (ra (i) /= 0) then leading := false; end if;
                if not leading then expd (elen) := ra (i); elen := elen + 1; end if;
            end loop;
            if ral > 0 and leading then        -- all zero: one 0x00 (5.1.6 d)
                expd (elen) := 0; elen := elen + 1;
            end if;
            h0 := elen;
            expd (elen) := cILA;                 elen := elen + 1;
            expd (elen) := 1;                    elen := elen + 1;
            expd (elen) := cmd * 4 + ral;        elen := elen + 1;   -- packet type 0b00
            expd (elen) := status;               elen := elen + 1;
            expd (elen) := cTLA;                 elen := elen + 1;
            expd (elen) := (xid / 256) mod 256;  elen := elen + 1;
            expd (elen) := xid mod 256;          elen := elen + 1;
            if readType then
                expd (elen) := 0;                    elen := elen + 1;   -- reserved
                expd (elen) := (dl / 65536) mod 256; elen := elen + 1;
                expd (elen) := (dl / 256) mod 256;   elen := elen + 1;
                expd (elen) := dl mod 256;           elen := elen + 1;
            end if;
            expd (elen) := crc (expd, h0, elen - 1); elen := elen + 1;
        end procedure;

        procedure expectWriteReply (cmd, ral : integer; ra : raArray; status, xid : integer) is
        begin
            expectHeader (cmd, ral, ra, status, xid, false, 0);
            expd (elen) := 256; elen := elen + 1;
        end procedure;

        -- read / RMW reply with data taken from rdata (0..dl-1)
        procedure expectReadReply (cmd, ral : integer; ra : raArray; status, xid, dl : integer) is
            variable d0 : integer;
        begin
            expectHeader (cmd, ral, ra, status, xid, true, dl);
            d0 := elen;
            for i in 0 to dl - 1 loop
                expd (elen) := rdata (i); elen := elen + 1;
            end loop;
            expd (elen) := crc (expd, d0, elen - 1); elen := elen + 1;
            if dl = 0 then expd (elen - 1) := 0; end if;
            expd (elen) := 256; elen := elen + 1;
        end procedure;

        ------------------------------------------------------------------
        procedure waitQuiet (cycles : integer := 400) is
            variable quiet : integer := 0;
        begin
            for i in 0 to 100000 loop
                wait until rising_edge (clock);
                if modelRxLevel = 0 and commandStateOut = commandStateIdle and
                   replyStateOut = replyStateIdle and busMasterStrobeOut = '0' then
                    quiet := quiet + 1;
                else
                    quiet := 0;
                end if;
                exit when quiet >= cycles;
            end loop;
        end procedure;

        -- Wait for the next reply; true if one arrived.
        procedure waitReply (got : out boolean; timeout : integer := 100000) is
        begin
            got := false;
            for i in 0 to timeout loop
                if replyCount > nextReply then got := true; exit; end if;
                wait until rising_edge (clock);
            end loop;
        end procedure;

        impure function replyText (k : natural) return string is
            variable s : line;
        begin
            for i in replyStart (k) to replyEnd (k) - 1 loop
                exit when i - replyStart (k) >= 24;
                write (s, hex2 (replyLog (i)) & " ");
            end loop;
            return s.all;
        end function;

        impure function expText return string is
            variable s : line;
        begin
            for i in 0 to elen - 1 loop
                exit when i >= 24;
                write (s, hex2 (expd (i)) & " ");
            end loop;
            return s.all;
        end function;

        procedure checkReply (name, clause : string) is
            variable got  : boolean;
            variable same : boolean;
            variable k    : natural;
        begin
            waitReply (got);
            if not got then
                result (name, false, clause, "no reply received; expected " & expText);
                return;
            end if;
            k := nextReply; nextReply := nextReply + 1;
            same := (replyEnd (k) - replyStart (k)) = elen;
            if same then
                for i in 0 to elen - 1 loop
                    if replyLog (replyStart (k) + i) /= expd (i) then same := false; end if;
                end loop;
            end if;
            if same then
                result (name, true, clause);
            else
                result (name, false, clause, "reply mismatch" & LF &
                        "      expected: " & expText & LF &
                        "      received: " & replyText (k));
            end if;
        end procedure;

        procedure checkNoReply (name, clause : string) is
        begin
            waitQuiet;
            if replyCount > nextReply then
                result (name, false, clause, "unexpected reply: " & replyText (nextReply));
                nextReply := replyCount;
            else
                result (name, true, clause);
            end if;
        end procedure;

        -- Optional reply: returns status of the reply (-1 if none).
        procedure takeOptionalReply (status : out integer) is
        begin
            waitQuiet;
            if replyCount > nextReply then
                status := replyLog (replyStart (nextReply) + 3);   -- no path address used
                nextReply := replyCount;
            else
                status := -1;
            end if;
        end procedure;

        procedure checkMemory (name, clause : string) is
            variable bad   : integer := 0;
            variable first : integer := -1;
        begin
            waitQuiet (50);
            for i in shadow'range loop
                if memory (i) /= shadow (i) then
                    bad := bad + 1;
                    if first < 0 then first := i; end if;
                end if;
            end loop;
            if bad = 0 then
                result (name & " (memory)", true, clause);
            else
                result (name & " (memory)", false, clause, integer'image (bad) &
                        " byte(s) differ, first at 0x" & hex2 (first / 256) & hex2 (first) &
                        " (expected " & hex2 (to_integer (unsigned (shadow (first)))) & ", memory " &
                        hex2 (to_integer (unsigned (memory (first)))) & ")");
                shadow := memory;     -- resynchronise for the following tests
            end if;
        end procedure;

        procedure resync (first, count : integer) is
        begin
            waitQuiet (50);
            for i in first to first + count - 1 loop
                shadow (i mod 65536) := memory (i mod 65536);
            end loop;
        end procedure;

        procedure nextTID is
        begin
            tid := (tid + 1) mod 65536;
        end procedure;

        function u32 (v : integer) return unsigned is
        begin
            return to_unsigned (v, 32);
        end function;

        function sb (v : integer) return std_logic_vector is
        begin
            return std_logic_vector (to_unsigned (v mod 256, 8));
        end function;

        -- Standard write (data from appendData) with expected memory update.
        procedure doWrite (name : string; cmd, addr, count : integer; ral : integer := 0;
                           rap : raArray := (others => 0)) is
            variable stat : integer;
        begin
            nextTID;
            header (1, cmd, ral, cKey, cTLA, rap, cILA, tid, 0, u32 (addr), count);
            appendData (count); appendDataCRC; send;
            if alignmentOK (addr, count) then
                stat := 0;
                for i in 0 to count - 1 loop
                    if (cmd mod 2) = 1 then
                        shadow ((addr + i) mod 65536) := sb (cdata (i));
                    else                                    -- single address
                        shadow ((addr - addr mod cNB + (i mod cNB)) mod 65536) := sb (cdata (i));
                    end if;
                end loop;
            else
                stat := 10;
            end if;
            if (cmd / 2) mod 2 = 1 then
                expectWriteReply (cmd, ral, rap, stat, tid);
                checkReply (name, "5.3.2/5.3.3.8");
            else
                checkNoReply (name, "5.3.3.8 b");
            end if;
            checkMemory (name, "5.3.3.6");
        end procedure;

        procedure doRead (name : string; cmd, addr, count : integer; ral : integer := 0;
                          rap : raArray := (others => 0)) is
            variable stat, dl : integer;
        begin
            nextTID;
            header (1, cmd, ral, cKey, cTLA, rap, cILA, tid, 0, u32 (addr), count);
            send;
            if alignmentOK (addr, count) then
                stat := 0; dl := count;
                for i in 0 to count - 1 loop
                    if (cmd mod 2) = 1 then
                        rdata (i) := to_integer (unsigned (shadow ((addr + i) mod 65536)));
                    else
                        rdata (i) := to_integer (unsigned (shadow ((addr - addr mod cNB + (i mod cNB)) mod 65536)));
                    end if;
                end loop;
            else
                stat := 10; dl := 0;
            end if;
            expectReadReply (cmd, ral, rap, stat, tid, dl);
            checkReply (name, "5.4.2/5.4.3.8");
        end procedure;

        procedure doRMW (name : string; addr, dl : integer; expectStatus : integer := -1) is
            variable nb, stat : integer;
        begin
            nextTID;
            nb := dl / 2;
            header (1, cRMW, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (addr), dl);
            appendData (dl); appendDataCRC; send;
            if expectStatus >= 0 then
                stat := expectStatus;
            elsif not alignmentOK (addr, nb) then
                stat := 10;
            else
                stat := 0;
            end if;
            if stat = 0 then
                for i in 0 to nb - 1 loop
                    rdata (i) := to_integer (unsigned (shadow ((addr + i) mod 65536)));
                    -- Written = (Mask AND Data) OR (NOT Mask AND Read)   (5.5.1.15 NOTE 3)
                    shadow ((addr + i) mod 65536) :=
                        (sb (cdata (nb + i)) and sb (cdata (i))) or
                        ((not sb (cdata (nb + i))) and shadow ((addr + i) mod 65536));
                end loop;
                expectReadReply (cRMW, 0, noRA, 0, tid, nb);
            else
                expectReadReply (cRMW, 0, noRA, stat, tid, 0);
            end if;
            checkReply (name, "5.5.2/5.5.3");
            checkMemory (name, "5.5.3.7");
        end procedure;

        -- Liveness check: a normal verified write must still work. If the core
        -- does not answer it is reset, so that the following tests are independent.
        procedure liveness (situation : string) is
            variable f0 : natural;
        begin
            f0 := nFail;
            doWrite ("liveness after " & situation, cWrIncVerifyReply, liveAddr, 8);
            liveAddr := liveAddr + 16;
            if nFail > f0 then
                report "core not responding after " & situation & " - resetting DUT" severity warning;
                reset <= '1';
                for i in 0 to 9 loop wait until rising_edge (clock); end loop;
                reset <= '0';
                for i in 0 to 9 loop wait until rising_edge (clock); end loop;
                waitQuiet (50);
                shadow    := memory;
                nextReply := replyCount;
            end if;
        end procedure;

    begin
        reset <= '1';
        for i in 0 to 9 loop wait until rising_edge (clock); end loop;
        reset <= '0';
        for i in 0 to 9 loop wait until rising_edge (clock); end loop;
        report "===== RMAP compliance test, bus width " & integer'image (gBusWidth) & " bit =====";

        -------------------------------------------------------------------
        -- 1. Normal operation
        -------------------------------------------------------------------
        doWrite ("write, incrementing, verify, reply, 16 B", cWrIncVerifyReply, 16#1000#, 16);
        doRead  ("read, incrementing, 16 B", cReadInc, 16#1000#, 16);
        doWrite ("write, incrementing, no verify, no reply, 64 B", cWrIncNoVerifyNoReply, 16#2000#, 64);
        doWrite ("write, incrementing, no verify, reply, 256 B", cWrIncNoVerifyReply, 16#2100#, 256);
        doWrite ("write, incrementing, verify, no reply, 32 B", cWrIncVerifyNoReply, 16#2400#, 32);
        doRead  ("read, incrementing, 300 B", cReadInc, 16#2000#, 300);
        doWrite ("write, single address, verify, reply, 8 B", cWrSingleVerifyReply, 16#3000#, 8);
        doWrite ("write, single address, no verify, reply, 8 B", cWrSingleNoVerifyReply, 16#3010#, 8);
        doWrite ("write, single address, no verify, no reply, 8 B", cWrSingleNoVerifyNoReply, 16#3020#, 8);
        doRead  ("read, single address, 8 B", cReadSingle, 16#3000#, 8);
        doWrite ("write, verify, 2048 B (buffer size)", cWrIncVerifyReply, 16#6000#, 2048);
        doWrite ("write, no verify, 3000 B (> buffer)", cWrIncNoVerifyReply, 16#8000#, 3000);
        doRead  ("read back 3000 B", cReadInc, 16#8000#, 3000);
        doRMW   ("RMW, 4 B (Data Length 8)", 16#4000#, 8);
        doRMW   ("RMW, 2 B (Data Length 4)", 16#4004#, 4);
        doRMW   ("RMW, 1 B (Data Length 2), offset 1", 16#4009#, 2);
        doRMW   ("RMW, 3 B (Data Length 6)", 16#4010#, 6);

        -- Reply SpaceWire Address mapping (Table 5-3)
        ra := (0, 0, 1, 2, others => 0);
        doWrite ("reply address 00 00 01 02 -> 01 02", cWrIncVerifyReply, 16#1100#, 4, 1, ra);
        ra := (0, 1, 0, 2, others => 0);
        doWrite ("reply address 00 01 00 02 -> 01 00 02", cWrIncVerifyReply, 16#1104#, 4, 1, ra);
        ra := (0, 0, 0, 1, 2, 3, 4, 5, others => 0);
        doRead  ("reply address 00 00 00 01 02 03 04 05 -> 01 .. 05", cReadInc, 16#1100#, 8, 2, ra);
        ra := (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12);
        doWrite ("reply address 12 bytes", cWrIncVerifyReply, 16#1108#, 4, 3, ra);
        ra := (0, 0, 0, 0, others => 0);
        doWrite ("reply address 00 00 00 00 -> single 00 (5.1.6 d)", cWrIncVerifyReply, 16#110C#, 4, 1, ra);

        -- Back-to-back commands queued in the receive FIFO
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1200#), 8);
        appendData (8); appendDataCRC; send;
        for i in 0 to 7 loop shadow (16#1200# + i) := sb (cdata (i)); end loop;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 0, tid);
        a := tid; nextTID;
        header (1, cReadInc, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1200#), 8);
        send;
        checkReply ("back-to-back: write reply", "5.3.2");
        for i in 0 to 7 loop rdata (i) := to_integer (unsigned (shadow (16#1200# + i))); end loop;
        expectReadReply (cReadInc, 0, noRA, 0, tid, 8);
        checkReply ("back-to-back: read reply", "5.4.2");

        -- Transmit FIFO back-pressure during a long read reply
        nextTID;
        header (1, cReadInc, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#2000#), 512);
        send;
        for i in 0 to 511 loop rdata (i) := to_integer (unsigned (shadow (16#2000# + i))); end loop;
        expectReadReply (cReadInc, 0, noRA, 0, tid, 512);
        for i in 0 to 20000 loop
            uniform (s1, s2, r);
            if r < 0.4 then modelTxFull <= '1'; else modelTxFull <= '0'; end if;
            wait until rising_edge (clock);
            exit when replyCount > nextReply;
        end loop;
        modelTxFull <= '0';
        checkReply ("read 512 B with transmit FIFO back-pressure", "5.4.2");

        -------------------------------------------------------------------
        -- 2. Header errors (5.3.3.4, 5.4.3.4)
        -------------------------------------------------------------------
        nextTID;
        n := authRequests;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1300#), 4);
        pkt (plen - 1) := (pkt (plen - 1) + 1) mod 256;          -- corrupt header CRC
        appendData (4); appendDataCRC; send;
        checkNoReply ("header CRC error: no reply", "5.3.3.4.5");
        checkMemory ("header CRC error: no write", "5.3.3.4.5");
        result ("header CRC error: user application not asked to authorise",
                authRequests = n, "5.3.3.4.8 / 5.3.3.5.1",
                "requestAuthorization was asserted before the header CRC was checked");

        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1300#), 4, 2);
        appendData (4); appendDataCRC; send;
        checkNoReply ("protocol identifier /= 0x01: ignored", "5.3.3.4.1");
        checkMemory ("protocol identifier /= 0x01", "5.3.3.4.1");

        for t in 0 to 1 loop
            nextTID;
            header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1300#), 4);
            plen := 9;                                            -- cut inside the header
            send (t);
            if t = 0 then checkNoReply ("incomplete header (EOP): no reply", "5.3.3.4.2");
            else checkNoReply ("incomplete header (EEP): no reply", "5.3.3.4.2"); end if;
        end loop;

        -- Invalid command codes (Table 5-1)
        for c in 0 to 7 loop
            if c = 0 or c = 1 or c = 4 or c = 5 or c = 6 then
                nextTID;
                header (1, c, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1300#), 4);
                send;
                if c = 6 then
                    expectReadReply (c, 0, noRA, 2, tid, 0);
                    checkReply ("invalid command code 0b0110: error 2 reply", "5.3.3.4.7");
                else
                    checkNoReply ("invalid command code 0b" &
                                  integer'image (c / 4 mod 2) & integer'image (c / 2 mod 2) &
                                  integer'image (c mod 2) & " (reply bit clear): no reply", "5.3.3.4.7");
                end if;
            end if;
        end loop;

        -- Unused packet types 0b10 / 0b11 (5.3.3.4.6: no reply required, reply with
        -- error 2 allowed; the command must not be executed)
        nextTID;
        header (2, cReadInc, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1000#), 4);
        send;
        takeOptionalReply (st);
        result ("unused packet type 0b10 (read): discarded" & " (reply status " & integer'image (st) & ")",
                st = -1 or st = 2, "5.4.3.4.6");
        liveness ("unused packet type 0b10 read");

        nextTID;
        header (3, cWrIncNoVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1400#), 8);
        appendData (8); appendDataCRC; send;
        takeOptionalReply (st);
        result ("unused packet type 0b11 (write, no verify): discarded" & " (reply status " & integer'image (st) & ")",
                st = -1 or st = 2, "5.3.3.4.6");
        checkMemory ("unused packet type 0b11 (write, no verify): no write", "5.3.3.4.6 a.1");
        liveness ("unused packet type 0b11 non-verified write");

        nextTID;
        header (3, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1400#), 8);
        appendData (8); appendDataCRC; send;
        takeOptionalReply (st);
        result ("unused packet type 0b11 (write, verify): discarded" & " (reply status " & integer'image (st) & ")",
                st = -1 or st = 2, "5.3.3.4.6");
        checkMemory ("unused packet type 0b11 (write, verify): no write", "5.3.3.4.6 a.1");
        liveness ("unused packet type 0b11 verified write");

        nextTID;
        header (0, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1400#), 8);
        appendData (8); appendDataCRC; send;
        takeOptionalReply (st);
        if st = -1 then
            info ("reply packet (type 0b00) received by target", "discarded, no reply");
        else
            info ("reply packet (type 0b00) received by target",
                  "answered with an error reply (status " & integer'image (st) &
                  "); a target answering reply packets can create reply loops");
        end if;
        checkMemory ("reply packet (type 0b00): no write", "5.3.3.4.8");
        liveness ("reply packet type 0b00");


        -------------------------------------------------------------------
        -- 3. Authorisation (5.3.3.5)
        -------------------------------------------------------------------
        nextTID;
        header (1, cWrIncVerifyReply, 0, 16#11#, cTLA, noRA, cILA, tid, 0, u32 (16#1500#), 8);
        appendData (8); appendDataCRC; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 3, tid);
        checkReply ("invalid key: error 3", "5.3.3.5.2");
        checkMemory ("invalid key: no write", "5.3.3.5.2");

        nextTID;
        header (1, cReadInc, 0, cKey, 16#22#, noRA, cILA, tid, 0, u32 (16#1500#), 8);
        send;
        -- reply carries the Target Logical Address of the command (0x22)
        expectReadReply (cReadInc, 0, noRA, 12, tid, 0);
        expd (4) := 16#22#; expd (11) := crc (expd, 0, 10);
        checkReply ("invalid target logical address: error 12", "5.4.3.5.3");

        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, unsigned'(x"BAD01000"), 8);
        appendData (8); appendDataCRC; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 10, tid);
        checkReply ("command rejected by user application: error 10", "5.3.3.5.4");

        doWrite ("2 B at odd address (implementation alignment rule)", cWrIncVerifyReply, 16#1601#, 2);
        doWrite ("3 B write (implementation alignment rule)", cWrIncVerifyReply, 16#1610#, 3);
        doRead  ("6 B read at offset 2 (implementation alignment rule)", cReadInc, 16#1622#, 6);

        -------------------------------------------------------------------
        -- 4. Data errors on write (5.3.3.6)
        -------------------------------------------------------------------
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1700#), 16);
        appendData (16); appendDataCRC;
        pkt (plen - 1) := (pkt (plen - 1) + 1) mod 256; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 4, tid);
        checkReply ("verified write, data CRC error: error 4", "5.3.3.6.5");
        checkMemory ("verified write, data CRC error: no write", "5.3.3.6.5 a.1");

        nextTID;
        header (1, cWrIncNoVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1710#), 16);
        appendData (16); appendDataCRC;
        pkt (plen - 1) := (pkt (plen - 1) + 1) mod 256; send;
        expectWriteReply (cWrIncNoVerifyReply, 0, noRA, 4, tid);
        checkReply ("unverified write, data CRC error: error 4", "5.3.3.6.10");
        for i in 0 to 15 loop shadow (16#1710# + i) := sb (cdata (i)); end loop;
        checkMemory ("unverified write, data CRC error: data transferred before the error is reported", "5.3.3.6.10 NOTE 1");

        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1720#), 16);
        appendData (8); send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 5, tid);
        checkReply ("verified write, early EOP in data: error 5", "5.3.3.6.6");
        checkMemory ("verified write, early EOP: no write", "5.3.3.6.6 a.1");

        nextTID;
        header (1, cWrIncNoVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1730#), 16);
        appendData (8); send;
        expectWriteReply (cWrIncNoVerifyReply, 0, noRA, 5, tid);
        checkReply ("unverified write, early EOP in data: error 5", "5.3.3.6.11");
        resync (16#1730#, 16);

        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1740#), 16);
        appendData (8); send (1);
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 7, tid);
        checkReply ("verified write, EEP in data: error 7", "5.3.3.6.8");
        checkMemory ("verified write, EEP: no write", "5.3.3.6.8 a.1");

        nextTID;
        header (1, cWrIncNoVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1750#), 16);
        appendData (8); send (1);
        expectWriteReply (cWrIncNoVerifyReply, 0, noRA, 7, tid);
        checkReply ("unverified write, EEP in data: error 7", "5.3.3.6.13");
        resync (16#1750#, 16);

        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1760#), 16);
        send (1);
        checkNoReply ("EEP immediately after header: no reply", "5.3.3.4.3");
        checkMemory ("EEP immediately after header: no write", "5.3.3.4.3");

        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1760#), 16);
        send (0);
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 5, tid);
        checkReply ("EOP immediately after header (Data Length 16): error 5 reply", "5.3.3.6.6");
        checkMemory ("EOP immediately after header: no write", "5.3.3.6.6 a.1");

        -- too much data: 4 extra bytes, data CRC computed over everything sent
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1770#), 16);
        appendData (20);
        if pkt (dataStart + 16) = crc (pkt, dataStart, dataStart + 15) then
            pkt (dataStart + 16) := (pkt (dataStart + 16) + 1) mod 256;
        end if;
        appendDataCRC; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 6, tid);
        checkReply ("verified write, too much data: error 6", "5.3.3.6.7");
        checkMemory ("verified write, too much data: no write", "5.3.3.6.7 a.1");

        nextTID;
        header (1, cWrIncNoVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1780#), 16);
        appendData (20);
        if pkt (dataStart + 16) = crc (pkt, dataStart, dataStart + 15) then
            pkt (dataStart + 16) := (pkt (dataStart + 16) + 1) mod 256;
        end if;
        appendDataCRC; send;
        expectWriteReply (cWrIncNoVerifyReply, 0, noRA, 6, tid);
        checkReply ("unverified write, too much data: error 6", "5.3.3.6.12");
        for i in 0 to 15 loop shadow (16#1780# + i) := sb (cdata (i)); end loop;
        checkMemory ("unverified write, too much data: Data Length bytes written", "5.3.3.6.12 a.1");

        -- verify buffer overrun
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#A000#), 2052);
        appendData (2052); appendDataCRC; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 9, tid);
        checkReply ("verified write 2052 B > buffer: error 9", "5.3.3.6.3");
        checkMemory ("verify buffer overrun: no write", "5.3.3.6.3 a.1");

        -- zero data length
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1790#), 0);
        appendDataCRC; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 0, tid);
        checkReply ("write, Data Length 0: success, nothing written", "5.3.1.12");
        checkMemory ("write, Data Length 0: no write", "5.3.1.12");
        liveness ("write with Data Length 0");

        -------------------------------------------------------------------
        -- 5. Read errors (5.4.3)
        -------------------------------------------------------------------
        nextTID;
        header (1, cReadInc, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1000#), 8);
        pkt (plen) := 16#AA#; pkt (plen + 1) := 16#BB#; plen := plen + 2; send;
        expectReadReply (cReadInc, 0, noRA, 6, tid, 0);
        checkReply ("read with data characters after header: error 6", "5.4.3.4.8");

        nextTID;
        header (1, cReadInc, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#1000#), 0);
        send;
        expectReadReply (cReadInc, 0, noRA, 0, tid, 0);
        checkReply ("read, Data Length 0: success, no data", "5.4.1.12");
        liveness ("read with Data Length 0");

        -------------------------------------------------------------------
        -- 6. Read-modify-write errors (5.5.3.4)
        -------------------------------------------------------------------
        doRMW ("RMW, Data Length 0: success (valid per 5.5.1.12 d)", 16#4020#, 0, 0);
        liveness ("RMW with Data Length 0");
        doRMW ("RMW, Data Length 3: error 11", 16#4020#, 3, 11);
        doRMW ("RMW, Data Length 10: error 11", 16#4020#, 10, 11);

        nextTID;
        header (1, cRMW, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#4030#), 8);
        appendData (8); appendDataCRC; pkt (plen - 1) := (pkt (plen - 1) + 1) mod 256; send;
        expectReadReply (cRMW, 0, noRA, 4, tid, 0);
        checkReply ("RMW, data CRC error: error 4", "5.5.3.4.10");
        checkMemory ("RMW, data CRC error: no read/write", "5.5.3.4.10 a.1");

        nextTID;
        header (1, cRMW, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#4030#), 8);
        appendData (4); send;
        expectReadReply (cRMW, 0, noRA, 5, tid, 0);
        checkReply ("RMW, early EOP: error 5", "5.5.3.4.11");
        checkMemory ("RMW, early EOP: no write", "5.5.3.4.11 a.1");

        nextTID;
        header (1, cRMW, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#4030#), 8);
        appendData (4); send (1);
        expectReadReply (cRMW, 0, noRA, 7, tid, 0);
        checkReply ("RMW, EEP in data: error 7", "5.5.3.4.14");
        checkMemory ("RMW, EEP: no write", "5.5.3.4.14 a.1");

        nextTID;
        header (1, cRMW, 0, cKey, cTLA, noRA, cILA, tid, 0, u32 (16#4030#), 8);
        appendData (10);
        if pkt (dataStart + 8) = crc (pkt, dataStart, dataStart + 7) then
            pkt (dataStart + 8) := (pkt (dataStart + 8) + 1) mod 256;
        end if;
        appendDataCRC; send;
        expectReadReply (cRMW, 0, noRA, 6, tid, 0);
        checkReply ("RMW, too much data: error 6", "5.5.3.4.12");
        checkMemory ("RMW, too much data: no write", "5.5.3.4.12 a.1");

        -------------------------------------------------------------------
        -- 7. Memory access errors (bus time-out)
        -------------------------------------------------------------------
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 0, unsigned'(x"DEAD0000"), 8);
        appendData (8); appendDataCRC; send;
        takeOptionalReply (st);
        result ("write, memory error: error reply (status " & integer'image (st) & ")",
                st > 0, "5.3.3.7 b / 5.6");
        liveness ("write bus time-out");

        nextTID;
        header (1, cReadInc, 0, cKey, cTLA, noRA, cILA, tid, 0, unsigned'(x"DEAD0000"), 8);
        send;
        -- 5.4.3.10 c: reply terminated by EEP (or data CRC + EOP). The header is
        -- not specified for an error detected before the header is sent.
        waitReply (gotReply);
        if gotReply then
            a := replyStart (nextReply); n := replyEnd (nextReply); nextReply := nextReply + 1;
            result ("read, memory error: reply terminated by EEP", replyLog (n - 1) = 257, "5.4.3.10 c",
                    "received: " & replyText (nextReply - 1));
            info ("read, memory error: reply header", "status " & integer'image (replyLog (a + 3)) &
                  ", Data Length " & integer'image (replyLog (a + 10)) & ", " & integer'image (n - a - 13) & " data byte(s) before EEP");
        else
            result ("read, memory error: reply terminated by EEP", false, "5.4.3.10 c", "no reply");
        end if;

        liveness ("read bus time-out");

        -------------------------------------------------------------------
        -- 8. Extended address
        -------------------------------------------------------------------
        nextTID;
        header (1, cWrIncVerifyReply, 0, cKey, cTLA, noRA, cILA, tid, 16#01#, u32 (16#1900#), 4);
        appendData (4); appendDataCRC; send;
        expectWriteReply (cWrIncVerifyReply, 0, noRA, 10, tid);
        checkReply ("extended address 0x01: user application rejects (status 10)", "5.3.3.4.8 / 5.3.3.5.4");
        checkMemory ("extended address 0x01: no write", "5.3.3.5.4");
        result ("user application receives full header (instruction, initiator LA, transaction ID, extended address)",
                to_integer (unsigned (seenInstruction)) = pkt (2) and to_integer (unsigned (seenILA)) = cILA and
                to_integer (unsigned (seenTID)) = tid and to_integer (unsigned (seenExt)) = 1,
                "5.3.3.4.8");

        -------------------------------------------------------------------
        -- Summary
        -------------------------------------------------------------------
        waitQuiet;
        write (L, LF & "===== Summary (bus width " & integer'image (gBusWidth) & " bit): " &
               integer'image (nPass) & " passed, " & integer'image (nFail) & " failed, " &
               integer'image (nInfo) & " info =====" & LF);
        if nFail > 0 then
            write (L, "Deviations from ECSS-E-ST-50-52C:" & LF & failList.all);
        end if;
        if nInfo > 0 then
            write (L, "Information (behaviour left open by the standard):" & LF & infoList.all);
        end if;
        writeline (output, L);
        done <= true;
        wait;
    end process;

end sim;
