------------------------------------------------------------------------------
-- The MIT License (MIT)
--
-- Copyright (c) <2013> <Shimafuji Electric Inc., Osaka University, JAXA>
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in
-- all copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
-- THE SOFTWARE.
-------------------------------------------------------------------------------
-- Vendor-independent 512 x 8 RMAP CRC look-up ROM.
--
-- Drop-in replacement for the former Xilinx (blk_mem_gen + crcData.coe) and
-- Altera (altsyncram + crcData.hex) cores. The table is computed at
-- elaboration time, so no memory initialisation file is needed:
--
--   address(8) = '0' : RMAP CRC Revision E table (MSB first, poly 0x07)
--   address(8) = '1' : RMAP CRC Revision F table (ECSS-E-ST-50-52C,
--                      LSB first / reflected, poly 0x07 -> 0xE0)
--
-- Each entry is the CRC register value after shifting one byte (the address
-- low byte, i.e. "crc xor data") into a cleared register. The contents are
-- bit-identical to the original crcData.coe / crcData.hex files.
--
-- Timing matches the original cores: the address is registered and dataOut
-- is valid one clock after the address is applied.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;

entity RMAPTargetIPCRCRom is
    port (
        clock   : in  std_logic;
        address : in  std_logic_vector (8 downto 0);
        dataOut : out std_logic_vector (7 downto 0)
        );
end RMAPTargetIPCRCRom;

architecture rtl of RMAPTargetIPCRCRom is

    type crcTableArray is array (0 to 511) of std_logic_vector (7 downto 0);

    -- RMAP CRC Revision E: shift MSB first, polynomial x^8 + x^2 + x + 1.
    function crcRevisionE (data : natural) return std_logic_vector is
        variable crc : unsigned (7 downto 0);
    begin
        crc := to_unsigned (data, 8);
        for i in 0 to 7 loop
            if (crc (7) = '1') then
                crc := (crc (6 downto 0) & '0') xor x"07";
            else
                crc := crc (6 downto 0) & '0';
            end if;
        end loop;
        return std_logic_vector (crc);
    end function;

    -- RMAP CRC Revision F (ECSS-E-ST-50-52C): shift LSB first, reflected
    -- polynomial.
    function crcRevisionF (data : natural) return std_logic_vector is
        variable crc : unsigned (7 downto 0);
    begin
        crc := to_unsigned (data, 8);
        for i in 0 to 7 loop
            if (crc (0) = '1') then
                crc := ('0' & crc (7 downto 1)) xor x"E0";
            else
                crc := '0' & crc (7 downto 1);
            end if;
        end loop;
        return std_logic_vector (crc);
    end function;

    function buildCRCTable return crcTableArray is
        variable table : crcTableArray;
    begin
        for i in 0 to 255 loop
            table (i)       := crcRevisionE (i);
            table (i + 256) := crcRevisionF (i);
        end loop;
        return table;
    end function;

    constant cCRCTable : crcTableArray := buildCRCTable;

begin

    rom : process (clock)
    begin
        if (clock'event and clock = '1') then
            dataOut <= cCRCTable (to_integer (unsigned (address)));
        end if;
    end process;

end rtl;
